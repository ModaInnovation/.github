#!/bin/bash
set -euo pipefail
umask 077

if [[ "${GITHUB_ACTIONS:-}" == "true" && -z "${MODA_SIGNING_DIR:-}" && -n "${RUNNER_TEMP:-}" ]]; then
    MODA_SIGNING_DIR="${RUNNER_TEMP}/moda-signing"
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
moda_load_config

if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then
    if [[ "$MODA_SIGNING_DIR" != /* || "$MODA_SIGNING_DIR" == *".."* ]]; then
        echo "CI 签名目录必须为不含 .. 的绝对路径：$MODA_SIGNING_DIR" >&2
        exit 1
    fi
    if [[ -n "${GITHUB_WORKSPACE:-}" ]]; then
        if ! python3 - "$GITHUB_WORKSPACE" "$MODA_SIGNING_DIR" <<'PY'
import os
import sys

ws = os.path.realpath(sys.argv[1])
sd = os.path.realpath(sys.argv[2])
if sd == ws or sd.startswith(ws + os.sep):
    raise SystemExit(1)
PY
        then
            echo "CI 签名目录严禁位于 GITHUB_WORKSPACE 内：$MODA_SIGNING_DIR" >&2
            exit 1
        fi
    fi
fi

: "${KEYCHAIN_BASE64:?缺少签名钥匙串}"
: "${KEYCHAIN_PASSWORD:?缺少钥匙串密码}"
: "${SPARKLE_KEY:?缺少更新签名密钥}"

require_sha256="${REQUIRE_SIGNING_CERT_SHA256:-true}"
if [[ "$require_sha256" != "false" ]]; then
    : "${SIGNING_CERT_SHA256:?缺少正式签名证书 SHA-256 指纹}"
fi

mkdir -p "$MODA_SIGNING_DIR"
chmod 700 "$MODA_SIGNING_DIR"
keychain="$MODA_SIGNING_DIR/${MODA_APP_NAME}.keychain-db"
public_cer="$MODA_SIGNING_DIR/public.cer"
trap 'rm -f -- "$public_cer"' EXIT

printf '%s' "$KEYCHAIN_BASE64" | /usr/bin/base64 -D > "$keychain"
printf '%s' "$KEYCHAIN_PASSWORD" > "$MODA_SIGNING_DIR/unlock"
printf '%s' "$SPARKLE_KEY" > "$MODA_SIGNING_DIR/sparkle.ed25519"

/usr/bin/security find-certificate -c "$MODA_SIGNING_CERT_NAME" -p "$keychain" > "$public_cer"

if [[ -n "${SIGNING_CERT_SHA256:-}" ]]; then
    expected=$(printf '%s' "$SIGNING_CERT_SHA256" | tr -d ':' | tr '[:lower:]' '[:upper:]')
    if [[ ! "$expected" =~ ^[A-F0-9]{64}$ ]]; then
        echo "正式签名证书 SHA-256 指纹格式无效。" >&2
        exit 1
    fi
    actual=$(/usr/bin/openssl x509 -in "$public_cer" -noout -fingerprint -sha256 | cut -d= -f2 | tr -d ':' | tr '[:lower:]' '[:upper:]')
    if [[ "$actual" != "$expected" ]]; then
        echo "签名身份与正式证书不匹配。" >&2
        exit 1
    fi
fi

/usr/bin/openssl x509 -in "$public_cer" -noout -fingerprint -sha1 | cut -d= -f2 | tr -d ':' > "$MODA_SIGNING_DIR/identity.sha1"
rm -f -- "$public_cer"
