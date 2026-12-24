#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
moda_load_config

sparkle=${1:-}
output=${2:?请提供可执行文件路径}
bundles_dir=${3:-$(dirname "$output")}

if [[ -n "${MODA_COMPILE_SCRIPT:-}" ]]; then
    : "${sparkle:?请提供 Sparkle 目录}"
    if [[ ! -f "$MODA_COMPILE_SCRIPT" ]]; then
        echo "未找到自定义编译脚本：$MODA_COMPILE_SCRIPT" >&2
        exit 1
    fi
    exec bash "$MODA_COMPILE_SCRIPT" "$sparkle" "$output" "$bundles_dir"
fi

build_mode="${MODA_BUILD_MODE:-swiftc}"
case "$build_mode" in
    swiftc)
        : "${sparkle:?请提供 Sparkle 目录}"
        min_macos=$(plutil -extract LSMinimumSystemVersion raw "$MODA_INFO_PLIST")
        source_dir="${MODA_SOURCE_DIR:-Sources/${MODA_APP_NAME}}"
        swiftc -O -whole-module-optimization -num-threads 3 \
            -target "arm64-apple-macos${min_macos}" -swift-version 5 \
            -F "$sparkle" -framework Sparkle \
            -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
            "$source_dir"/*.swift -o "$output"
        ;;
    swiftpm)
        if [[ ! -f Package.swift ]]; then
            echo "swiftpm 构建模式需要在仓库根目录提供 Package.swift。" >&2
            exit 1
        fi
        scratch="${MODA_SWIFTPM_SCRATCH_PATH:-.build/release-spm}"
        spm_cache_args=()
        if [[ -n "${MODA_SWIFTPM_CACHE_PATH:-}" ]]; then
            spm_cache_args=(--cache-path "$MODA_SWIFTPM_CACHE_PATH")
        fi
        swift build -c release --arch arm64 --scratch-path "$scratch" \
            ${spm_cache_args[@]+"${spm_cache_args[@]}"} \
            -Xlinker -rpath -Xlinker @executable_path/../Frameworks
        bin_dir=$(swift build -c release --arch arm64 --scratch-path "$scratch" \
            ${spm_cache_args[@]+"${spm_cache_args[@]}"} --show-bin-path)
        built="$bin_dir/${MODA_APP_NAME}"
        if [[ ! -f "$built" ]]; then
            echo "未找到 SwiftPM 可执行产物：$built" >&2
            exit 1
        fi
        [[ $(lipo -archs "$built") == arm64 ]]
        mkdir -p "$(dirname "$output")" "$bundles_dir"
        install -m 755 "$built" "$output"
        shopt -s nullglob
        for bundle in "$bin_dir"/*.bundle; do
            base=$(basename "$bundle")
            rm -rf "${bundles_dir:?}/$base"
            ditto --noextattr --norsrc "$bundle" "$bundles_dir/$base"
        done
        shopt -u nullglob
        ;;
    *)
        echo "未知的编译模式：$build_mode（仅支持 swiftc 或 swiftpm）" >&2
        exit 1
        ;;
esac
