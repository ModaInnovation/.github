#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
moda_load_config

unsigned_only=false
if [[ "${MODA_UNSIGNED_ONLY:-}" == "1" || "${MODA_UNSIGNED_ONLY:-}" == "true" ]]; then
    unsigned_only=true
fi

while [[ $# -gt 0 ]]; do
    case "$1" in
        --unsigned)
            unsigned_only=true
            shift
            ;;
        -h|--help)
            echo "用法: build.sh [--unsigned]"
            exit 0
            ;;
        *)
            echo "未知参数：$1" >&2
            exit 1
            ;;
    esac
done

output_dir="$MODA_OUTPUT_DIR"
signing_dir="$MODA_SIGNING_DIR"
identity="$MODA_SIGN_IDENTITY"
keychain="$signing_dir/${MODA_APP_NAME}.keychain-db"

if [[ "$unsigned_only" == false && -z "$identity" && ( ! -s "$signing_dir/identity.sha1" || ! -s "$keychain" || ! -s "$signing_dir/unlock" ) ]]; then
    echo "首次构建请先运行 ./setup-signing.sh。" >&2
    exit 1
fi

mkdir -p "$output_dir"
work=$(mktemp -d "$output_dir/.${MODA_APP_NAME}.XXXXXX")
sparkle=""
cleanup() {
    rm -rf -- "$work"
    if [[ -n "$sparkle" ]]; then
        rm -rf -- "$sparkle"
    fi
}
trap cleanup EXIT

sparkle=$(bash "$SCRIPT_DIR/sparkle.sh")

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
    if [[ -L "$prebuilt_dir/Metadata.appintents" ]]; then
        echo "预编译 Metadata.appintents 禁止为符号链接。" >&2
        exit 1
    elif [[ -d "$prebuilt_dir/Metadata.appintents" ]]; then
        appintents_links=$(find "$prebuilt_dir/Metadata.appintents" -type l)
        if [[ -n "$appintents_links" ]]; then
            echo "预编译 Metadata.appintents 包含非法符号链接。" >&2
            exit 1
        fi
        ditto --noextattr --norsrc "$prebuilt_dir/Metadata.appintents" "$app/Contents/Resources/Metadata.appintents"
    fi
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

resources_root=$(cd Resources && pwd -P)

copy_resource() {
    local rel=$1
    if [[ -z "$rel" || "$rel" == /* || "$rel" == "." || "$rel" == *".."* || "$rel" == *"\\"* ]]; then
        echo "非法资源路径（禁止绝对路径或 .. 路径穿越）：$rel" >&2
        exit 1
    fi
    local src="Resources/$rel"
    local dst="$app/Contents/Resources/$rel"
    if [[ -L "$src" ]]; then
        echo "非法资源路径（禁止符号链接）：$rel" >&2
        exit 1
    fi
    if [[ ! -e "$src" ]]; then
        echo "缺少打包资源：$src" >&2
        exit 1
    fi
    local resolved_parent resolved_target
    if [[ -d "$src" ]]; then
        resolved_target=$(cd "$src" && pwd -P)
    else
        resolved_parent=$(cd "$(dirname "$src")" && pwd -P)
        resolved_target="$resolved_parent/$(basename "$src")"
    fi
    if [[ "$resolved_target" != "$resources_root"/* ]]; then
        echo "非法资源路径（解析结果越出 Resources 目录）：$rel" >&2
        exit 1
    fi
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
        entries=()
        read -ra entries <<< "$line" || true
        for entry in ${entries[@]+"${entries[@]}"}; do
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

if [[ "$unsigned_only" == true ]]; then
    if [[ -e "$output_dir/${MODA_APP_NAME}.app" ]]; then
        mv "$output_dir/${MODA_APP_NAME}.app" "$work/previous.app"
    fi
    if ! mv "$app" "$output_dir/${MODA_APP_NAME}.app"; then
        if [[ -d "$work/previous.app" ]]; then
            mv "$work/previous.app" "$output_dir/${MODA_APP_NAME}.app"
        fi
        exit 1
    fi
    echo "$output_dir/${MODA_APP_NAME}.app"
    exit 0
fi

bash "$SCRIPT_DIR/sign-and-package.sh" --unsigned-app "$app" --sparkle-dir "$sparkle"
