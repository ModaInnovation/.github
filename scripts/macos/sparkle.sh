#!/bin/bash
set -euo pipefail

# 单一真源：集中维护 Sparkle 版本与官方安装包 SHA-256 校验和。
SPARKLE_VERSION=2.11.0
SPARKLE_TAR_SHA256=34940e60a4f8a0b1c3bcbb8a6ecc15a0708b55d0b667e9a3bfc732df354bb89e
SPARKLE_ZIP_SHA256=f5328479d1cc4474e22ee872b4bba05f1db736490aedf9edfa50cf07f98a6c15
SPARKLE_CACHE_DIR="${MODA_SPARKLE_CACHE_DIR:-/opt/moda-cache/sparkle}"

copy_verified_cache() {
    local cached=$1 dest=$2 expected_sha=$3 actual_sha tmp
    [[ -f "$cached" && ! -L "$cached" ]] || return 1
    tmp=$(mktemp "$(dirname "$dest")/.sparkle-cache.XXXXXX")
    if ! cp "$cached" "$tmp"; then
        rm -f -- "$tmp"
        return 1
    fi
    actual_sha=$(shasum -a 256 "$tmp" | awk '{print tolower($1)}')
    if [[ "$actual_sha" != "$expected_sha" ]]; then
        rm -f -- "$tmp"
        return 1
    fi
    if ! mv "$tmp" "$dest"; then
        rm -f -- "$tmp"
        return 1
    fi
    return 0
}

case "${1:-}" in
    --version)
        printf '%s\n' "$SPARKLE_VERSION"
        exit 0
        ;;
    --spm-sha256)
        printf '%s\n' "$SPARKLE_ZIP_SHA256"
        exit 0
        ;;
    --spm)
        mkdir -p .build
        archive=".build/Sparkle-${SPARKLE_VERSION}.zip"
        if [[ -L "$archive" ]]; then
            echo "Sparkle 归档路径禁止为符号链接：$archive" >&2
            exit 1
        fi
        if [[ ! -f "$archive" ]]; then
            if ! copy_verified_cache "$SPARKLE_CACHE_DIR/Sparkle-${SPARKLE_VERSION}.zip" "$archive" "$SPARKLE_ZIP_SHA256" && \
                ! copy_verified_cache "$SPARKLE_CACHE_DIR/Sparkle-for-Swift-Package-Manager.zip" "$archive" "$SPARKLE_ZIP_SHA256"; then
                temp=$(mktemp .build/sparkle-zip.XXXXXX)
                trap 'rm -f "$temp"' EXIT
                curl -fsSL --retry 2 --proto '=https' --proto-redir '=https' \
                    "https://github.com/sparkle-project/Sparkle/releases/download/${SPARKLE_VERSION}/Sparkle-for-Swift-Package-Manager.zip" \
                    -o "$temp"
                mv "$temp" "$archive"
                trap - EXIT
            fi
        fi
        if [[ $(shasum -a 256 "$archive" | cut -d' ' -f1) != "$SPARKLE_ZIP_SHA256" ]]; then
            echo "Sparkle SPM 归档校验失败，请删除 $archive 后重试。" >&2
            exit 1
        fi
        printf '%s\n' "$PWD/$archive"
        exit 0
        ;;
    "")
        ;;
    *)
        echo "未知参数：$1（支持 --spm、--spm-sha256、--version 或无参数）" >&2
        exit 1
        ;;
esac

mkdir -p .build
archive=".build/Sparkle-${SPARKLE_VERSION}.tar.xz"
if [[ -L "$archive" ]]; then
    echo "Sparkle 归档路径禁止为符号链接：$archive" >&2
    exit 1
fi
# 每次解压到独立目录，允许测试和打包同时运行。
work=$(mktemp -d .build/sparkle.XXXXXX)
trap 'rm -rf "$work"' EXIT

if [[ ! -f "$archive" ]]; then
    if ! copy_verified_cache "$SPARKLE_CACHE_DIR/Sparkle-${SPARKLE_VERSION}.tar.xz" "$archive" "$SPARKLE_TAR_SHA256"; then
        curl --fail --silent --show-error --location --retry 2 --proto '=https' --proto-redir '=https' \
            "https://github.com/sparkle-project/Sparkle/releases/download/${SPARKLE_VERSION}/Sparkle-${SPARKLE_VERSION}.tar.xz" \
            -o "$work/archive"
        mv "$work/archive" "$archive"
    fi
fi

if [[ $(shasum -a 256 "$archive" | cut -d' ' -f1) != "$SPARKLE_TAR_SHA256" ]]; then
    echo "Sparkle 校验失败，请删除 $archive 后重试。" >&2
    exit 1
fi

tar xf "$archive" -C "$work" ./Sparkle.framework ./LICENSE ./bin/sign_update
trap - EXIT
printf '%s\n' "$PWD/$work"
