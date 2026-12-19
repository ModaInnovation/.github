#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
moda_load_config

sparkle=${1:?请提供 Sparkle 目录}
output=${2:?请提供可执行文件路径}
min_macos=$(plutil -extract LSMinimumSystemVersion raw "$MODA_INFO_PLIST")
source_dir="${MODA_SOURCE_DIR:-Sources/${MODA_APP_NAME}}"

swiftc -O -whole-module-optimization -num-threads 3 \
    -target "arm64-apple-macos${min_macos}" -swift-version 5 \
    -F "$sparkle" -framework Sparkle \
    -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
    "$source_dir"/*.swift -o "$output"
