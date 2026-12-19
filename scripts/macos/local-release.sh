#!/bin/bash
set -euo pipefail

# 本机签名发布模式（LOCAL_SIGNING=true）一键串联脚本：
# 用法：bash local-release.sh <vMAJOR.MINOR.PATCH> <previous-appcast.xml|--first>
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
moda_load_config

tag=${1:?请提供发布标签，例如 v0.1.0}
previous=${2:?请提供上一版 appcast.xml 路径或 --first}
export GITHUB_REF_NAME="${GITHUB_REF_NAME:-$tag}"

bash "$SCRIPT_DIR/release-version.sh" "$tag" "$previous"
if [[ -x ./build.sh ]]; then
    ./build.sh
else
    bash "$SCRIPT_DIR/build.sh"
fi
bash "$SCRIPT_DIR/appcast.sh"
bash "$SCRIPT_DIR/publish.sh"
