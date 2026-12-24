#!/bin/bash
set -euo pipefail
umask 077

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
moda_load_config

: "${MODA_PREBUILT:?请提供待签名的编译产物}"
: "${MODA_SIGNING_DIR:?请提供临时签名目录}"
[[ "$MODA_PREBUILT" == /* && "$MODA_SIGNING_DIR" == /* ]]

origin_root="$PWD"
expected_repo="${MODA_EXPECTED_REPO:-ModaInnovation/${MODA_APP_SLUG}}"
sparkle_version=$(bash "$SCRIPT_DIR/sparkle.sh" --version)

work=$(mktemp -d "$PWD/.build/rehearsal.XXXXXX")
trap 'rm -rf "$work"' EXIT
cp -R Resources "$work/"
[[ -d Scripts ]] && cp -R Scripts "$work/"
[[ -f build.sh ]] && cp -p build.sh "$work/"
[[ -d Sources ]] && ln -s "$origin_root/Sources" "$work/Sources"

mkdir -p "$work/.build" "$work/keys"
if [[ -f ".build/Sparkle-${sparkle_version}.tar.xz" ]]; then
    cp ".build/Sparkle-${sparkle_version}.tar.xz" "$work/.build/"
fi

cd "$work"
export MODA_INFRA_DIR="${MODA_INFRA_DIR:-$(cd "$SCRIPT_DIR/../.." && pwd)}"
export MODA_OUTPUT_DIR="$work/output"
plist=Resources/Info.plist
version=$(plutil -extract CFBundleShortVersionString raw "$plist")
build=$(plutil -extract CFBundleVersion raw "$plist")
feed=$(plutil -extract SUFeedURL raw "$plist")
expected_feed="${MODA_EXPECTED_FEED_URL:-https://github.com/${expected_repo}/releases/latest/download/appcast.xml}"
[[ "$feed" == "$expected_feed" ]]
[[ $(plutil -extract SUPublicEDKey raw "$plist" | base64 -D | wc -c) -eq 32 ]]
for field in SURequireSignedFeed SURequireFeedBundleIdentifier SUVerifyUpdateBeforeExtraction; do
    [[ $(plutil -extract "$field" raw "$plist") == true ]]
done

bash "$SCRIPT_DIR/release-version.sh" "v$version" --first

public_key=$(swift -e 'import Foundation
import CryptoKit
let key = Curve25519.Signing.PrivateKey()
try key.rawRepresentation.base64EncodedData().write(to: URL(fileURLWithPath: "keys/sparkle.ed25519"))
print(key.publicKey.rawRepresentation.base64EncodedString())')
plutil -replace SUPublicEDKey -string "$public_key" "$plist"

if [[ -x ./build.sh ]]; then
    ./build.sh
else
    bash "$SCRIPT_DIR/build.sh"
fi

# 自动校验全部本地化 .strings 文件的语法与产物一致性。
resources="$MODA_OUTPUT_DIR/${MODA_APP_NAME}.app/Contents/Resources"
shopt -s nullglob
for lproj in Resources/*.lproj; do
    for src_strings in "$lproj"/*.strings; do
        rel="${src_strings#Resources/}"
        plutil -lint -s "$resources/$rel"
        cmp "$src_strings" "$resources/$rel"
    done
done
shopt -u nullglob

if [[ -d "$resources/Metadata.appintents" && ! -L "$resources/Metadata.appintents" ]]; then
    appintents_links=$(find "$resources/Metadata.appintents" -type l)
    if [[ -z "$appintents_links" ]]; then
        prebuilt_dir=$(dirname "$MODA_PREBUILT")
        rm -rf -- "$prebuilt_dir/Metadata.appintents"
        ditto --noextattr --norsrc "$resources/Metadata.appintents" "$prebuilt_dir/Metadata.appintents"
    fi
fi

export MODA_SIGNING_DIR="$work/keys"
bash "$SCRIPT_DIR/appcast.sh"
xml="$MODA_OUTPUT_DIR/appcast.xml"
expected="${feed%/latest/download/appcast.xml}/download/v${version}/${MODA_APP_NAME}-${version}-arm64.dmg"
[[ $(xmllint --nonet --xpath 'string(/rss/channel/item/enclosure/@url)' "$xml") == "$expected" ]]

reject() {
    if bash "$SCRIPT_DIR/release-version.sh" "$@" >/dev/null 2>&1; then
        echo "意外接受了无效发布参数 $1。" >&2
        exit 1
    fi
}

next="v$((${version%%.*} + 1)).0.0"
reject "$next" --first
reject v1.2.3-beta "$xml"
reject "v$version" "$xml"
reject v0.0.0 "$xml"

sed "s|<title>${MODA_APP_NAME}</title>|<title>changed</title>|" "$xml" > "$work/changed.xml"
if cmp -s "$xml" "$work/changed.xml"; then
    exit 1
fi
reject "$next" "$work/changed.xml"

openssl rand -base64 32 | tr -d '\n' > "$work/sparkle.ed25519"
MODA_SIGNING_DIR="$work" reject "$next" "$xml"

bash "$SCRIPT_DIR/release-version.sh" "$next" "$xml"
[[ $(plutil -extract CFBundleVersion raw "$plist") == "$((build + 1))" ]]
[[ $(plutil -extract CFBundleShortVersionString raw "$plist") == "${next#v}" ]]

# 验证跳版本发布时 Sparkle 构建号不会倒退。
plutil -replace CFBundleVersion -string "$((build + 3))" "$plist"
bash "$SCRIPT_DIR/release-version.sh" "$next" "$xml"
[[ $(plutil -extract CFBundleVersion raw "$plist") == "$((build + 3))" ]]

echo "已验证签名、安装包、首发、升级及版本回退保护。"
