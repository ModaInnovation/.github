#!/bin/bash
# 供 Moda Innovation macOS 共享构建与发布脚本加载的公共配置解析库。
# 约定在应用仓库根目录（包含 Resources/Info.plist）中调用。

moda_env_var() {
    local suffix=$1
    local generic="MODA_${suffix}"
    local prefixed="${MODA_ENV_PREFIX}_${suffix}"
    if [[ -n "${!generic:-}" ]]; then
        printf '%s' "${!generic}"
    elif [[ -n "${!prefixed:-}" ]]; then
        printf '%s' "${!prefixed}"
    fi
}

moda_plist_get() {
    local key=$1
    local plist=$2
    if command -v plutil >/dev/null 2>&1; then
        plutil -extract "$key" raw "$plist"
        return $?
    fi
    command -v python3 >/dev/null 2>&1 || {
        echo "缺少 plutil 或 python3，无法读取 plist：$plist" >&2
        return 1
    }
    python3 - "$plist" "$key" <<'PY'
import plistlib
import sys

plist_path, key = sys.argv[1:3]
with open(plist_path, "rb") as fh:
    data = plistlib.load(fh)
if not isinstance(data, dict) or key not in data:
    raise SystemExit(1)
val = data[key]
if isinstance(val, bool):
    print("true" if val else "false")
elif isinstance(val, (str, int, float)):
    print(val)
else:
    raise SystemExit(1)
PY
}

moda_load_config() {
    local plist="${MODA_INFO_PLIST:-Resources/Info.plist}"
    if [[ ! -f "$plist" ]]; then
        echo "请在应用仓库根目录运行（未找到 $plist）。" >&2
        exit 1
    fi

    MODA_INFO_PLIST="$plist"
    if [[ -z "${MODA_APP_NAME:-}" ]]; then
        MODA_APP_NAME=$(moda_plist_get CFBundleName "$plist")
    fi
    if [[ ! "$MODA_APP_NAME" =~ ^[A-Za-z0-9]([A-Za-z0-9._-]| [A-Za-z0-9._-])*$ || "$MODA_APP_NAME" == *".."* ]]; then
        echo "无效的应用名称：$MODA_APP_NAME" >&2
        exit 1
    fi

    if [[ -z "${MODA_EXECUTABLE_NAME:-}" ]]; then
        if ! MODA_EXECUTABLE_NAME=$(moda_plist_get CFBundleExecutable "$plist" 2>/dev/null); then
            MODA_EXECUTABLE_NAME="$MODA_APP_NAME"
        fi
    fi
    if [[ ! "$MODA_EXECUTABLE_NAME" =~ ^[A-Za-z0-9]([A-Za-z0-9._-]| [A-Za-z0-9._-])*$ || "$MODA_EXECUTABLE_NAME" == *".."* ]]; then
        echo "无效的可执行文件名称：$MODA_EXECUTABLE_NAME" >&2
        exit 1
    fi

    MODA_BUNDLE_ID=$(moda_plist_get CFBundleIdentifier "$plist")
    if [[ -z "$MODA_BUNDLE_ID" ]]; then
        echo "缺少 CFBundleIdentifier：$plist" >&2
        exit 1
    fi
    if [[ ! "$MODA_BUNDLE_ID" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$ ]]; then
        echo "无效的 CFBundleIdentifier 格式：$MODA_BUNDLE_ID" >&2
        exit 1
    fi

    if [[ -z "${MODA_APP_SLUG:-}" ]]; then
        MODA_APP_SLUG=$(printf '%s' "$MODA_APP_NAME" | tr '[:upper:]' '[:lower:]' | tr -d ' ')
    fi
    if [[ -z "${MODA_ENV_PREFIX:-}" ]]; then
        MODA_ENV_PREFIX=$(printf '%s' "$MODA_APP_SLUG" | tr '[:lower:]' '[:upper:]' | tr -c 'A-Z0-9' '_')
        MODA_ENV_PREFIX="${MODA_ENV_PREFIX%_}"
    fi

    MODA_SIGNING_CERT_NAME="${MODA_SIGNING_CERT_NAME:-${MODA_APP_NAME} Build Signing}"
    MODA_ARTIFACT_NAME="${MODA_ARTIFACT_NAME:-${MODA_APP_SLUG}-arm64}"

    local git_output_dir git_signing_dir env_output_dir env_signing_dir
    git_output_dir=$(git config --local --get "${MODA_APP_SLUG}.outputDir" 2>/dev/null || true)
    git_signing_dir=$(git config --local --get "${MODA_APP_SLUG}.signingDir" 2>/dev/null || true)

    env_output_dir=$(moda_env_var OUTPUT_DIR)
    env_signing_dir=$(moda_env_var SIGNING_DIR)

    MODA_OUTPUT_DIR="${env_output_dir:-${git_output_dir:-${MODA_DEFAULT_OUTPUT_DIR:-$HOME/agent-output/apps/$MODA_APP_NAME}}}"
    MODA_SIGNING_DIR="${env_signing_dir:-${git_signing_dir:-${MODA_DEFAULT_SIGNING_DIR:-$HOME/agent-output/secrets/$MODA_APP_NAME/build}}}"
    MODA_SIGN_IDENTITY="$(moda_env_var SIGN_IDENTITY)"
    MODA_PREBUILT="$(moda_env_var PREBUILT)"

    export MODA_INFO_PLIST MODA_APP_NAME MODA_EXECUTABLE_NAME MODA_APP_SLUG MODA_ENV_PREFIX MODA_BUNDLE_ID
    export MODA_SIGNING_CERT_NAME MODA_ARTIFACT_NAME
    export MODA_OUTPUT_DIR MODA_SIGNING_DIR MODA_SIGN_IDENTITY MODA_PREBUILT
}
