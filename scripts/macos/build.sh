#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
moda_load_config

output_dir="$MODA_OUTPUT_DIR"
signing_dir="$MODA_SIGNING_DIR"
identity="$MODA_SIGN_IDENTITY"
keychain="$signing_dir/${MODA_APP_NAME}.keychain-db"

if [[ -z "$identity" && ( ! -s "$signing_dir/identity.sha1" || ! -s "$keychain" || ! -s "$signing_dir/unlock" ) ]]; then
    echo "首次构建请先运行 ./setup-signing.sh。" >&2
    exit 1
fi

mkdir -p "$output_dir"
work=$(mktemp -d "$output_dir/.${MODA_APP_NAME}.XXXXXX")
trap 'rm -rf "$work"' EXIT
sparkle=$(bash "$SCRIPT_DIR/sparkle.sh")
trap 'rm -rf "$work" "$sparkle"' EXIT

app="$work/disk/${MODA_APP_NAME}.app"
icons="$work/${MODA_APP_NAME}.iconset"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$app/Contents/Frameworks" "$icons"

executable="$app/Contents/MacOS/${MODA_APP_NAME}"
if [[ -n "$MODA_PREBUILT" ]]; then
    [[ $(lipo -archs "$MODA_PREBUILT") == arm64 ]]
    install -m 755 "$MODA_PREBUILT" "$executable"
    prebuilt_dir=$(dirname "$MODA_PREBUILT")
    shopt -s nullglob
    for bundle in "$prebuilt_dir"/*.bundle; do
        base=$(basename "$bundle")
        ditto --noextattr --norsrc "$bundle" "$app/Contents/Resources/$base"
    done
    shopt -u nullglob
else
    bash "$SCRIPT_DIR/compile.sh" "$sparkle" "$executable" "$app/Contents/Resources"
fi

icon_source="${MODA_ICON_SOURCE:-Resources/${MODA_APP_NAME}.png}"
for size in 16 32 128 256 512; do
    sips -s format png -z "$size" "$size" "$icon_source" --out "$icons/icon_${size}x${size}.png" >/dev/null
    sips -s format png -z "$((size * 2))" "$((size * 2))" "$icon_source" --out "$icons/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$icons" -o "$app/Contents/Resources/${MODA_APP_NAME}.icns"
cp -X "$MODA_INFO_PLIST" "$app/Contents/Info.plist"

copy_resource() {
    local rel=$1
    local src="Resources/$rel"
    local dst="$app/Contents/Resources/$rel"
    if [[ -d "$src" ]]; then
        mkdir -p "$(dirname "$dst")"
        ditto --noextattr --norsrc "$src" "$dst"
    elif [[ -f "$src" ]]; then
        mkdir -p "$(dirname "$dst")"
        cp -X "$src" "$dst"
    else
        echo "缺少打包资源：$src" >&2
        exit 1
    fi
}

if [[ -n "${MODA_EXTRA_RESOURCES:-}" ]]; then
    while IFS= read -r line; do
        for entry in $line; do
            [[ -n "$entry" ]] && copy_resource "$entry"
        done
    done <<< "$MODA_EXTRA_RESOURCES"
else
    shopt -s nullglob
    icon_base=$(basename "$icon_source")
    for item in Resources/*; do
        base=$(basename "$item")
        case "$base" in
            Info.plist|"$icon_base"|*.lproj) continue ;;
        esac
        copy_resource "$base"
    done
    shopt -u nullglob
fi

shopt -s nullglob
for lproj in Resources/*.lproj; do
    base=$(basename "$lproj")
    if [[ ! -d "$app/Contents/Resources/$base" ]]; then
        ditto --noextattr --norsrc "$lproj" "$app/Contents/Resources/$base"
    fi
done
shopt -u nullglob

if [[ -n "${MODA_POST_BUNDLE_SCRIPT:-}" ]]; then
    bash "$MODA_POST_BUNDLE_SCRIPT" "$app" "$work" "$sparkle"
fi

ditto --noextattr --norsrc --arch arm64 "$sparkle/Sparkle.framework" "$app/Contents/Frameworks/Sparkle.framework"
cp -X "$sparkle/LICENSE" "$app/Contents/Resources/Sparkle-LICENSE.txt"
codesign --verify --strict --deep "$app/Contents/Frameworks/Sparkle.framework"

if [[ -n "$identity" ]]; then
    codesign --force --options runtime --timestamp --sign "$identity" "$app"
else
    identity=$(<"$signing_dir/identity.sha1")
    [[ "$identity" =~ ^[A-Fa-f0-9]{40}$ ]]
    requirement="identifier \"${MODA_BUNDLE_ID}\" and certificate leaf = H\"${identity}\""
    (
        security unlock-keychain -p "$(<"$signing_dir/unlock")" "$keychain"
        trap 'security lock-keychain "$keychain"' EXIT
        codesign --force --timestamp=none --keychain "$keychain" --sign "$identity" \
            -r="designated => $requirement" "$app"
    )
    codesign --verify --strict -R="$requirement" "$app"
fi
codesign --verify --strict --deep "$app"

ln -s /Applications "$work/disk/Applications"
version=$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")
name="${MODA_APP_NAME}-${version}-arm64.dmg"
hdiutil create -quiet -volname "$MODA_APP_NAME" -srcfolder "$work/disk" -format UDZO -fs HFS+ "$work/$name"
hdiutil verify -quiet "$work/$name"

if [[ -e "$output_dir/${MODA_APP_NAME}.app" ]]; then
    mv "$output_dir/${MODA_APP_NAME}.app" "$work/previous.app"
fi
if ! mv "$app" "$output_dir/${MODA_APP_NAME}.app"; then
    if [[ -d "$work/previous.app" ]]; then
        mv "$work/previous.app" "$output_dir/${MODA_APP_NAME}.app"
    fi
    exit 1
fi
mv "$work/$name" "$output_dir/$name"
echo "$output_dir/${MODA_APP_NAME}.app"
echo "$output_dir/$name"
