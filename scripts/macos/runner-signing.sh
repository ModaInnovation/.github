#!/bin/bash
set -euo pipefail
umask 077

# 本脚本会改系统钥匙串信任：只允许 GitHub 托管机，或自托管的一次性虚拟机，物理机一律拒绝。
[[ "${RUNNER_OS:-}" == macOS ]] || exit 1
if [[ "${RUNNER_ENVIRONMENT:-}" != github-hosted ]]; then
    [[ "${RUNNER_ENVIRONMENT:-}" == self-hosted && "$(sysctl -n kern.hv_vmm_present)" == 1 ]] || {
        echo "::error::自托管跑机必须是虚拟机，拒绝修改物理机的系统钥匙串。" >&2
        exit 1
    }
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
moda_load_config

keychain="$MODA_SIGNING_DIR/${MODA_APP_NAME}.keychain-db"
certificate="$RUNNER_TEMP/${MODA_APP_NAME}.cer"
trap 'rm -f -- "$certificate"' EXIT
identity=$(<"$MODA_SIGNING_DIR/identity.sha1")
[[ "$identity" =~ ^[A-Fa-f0-9]{40}$ ]] || exit 1

# 仅在一次性跑机中配置自签证书的代码签名信任。
security list-keychains -d user -s "$keychain" "$HOME/Library/Keychains/login.keychain-db"
security unlock-keychain -p "$(<"$MODA_SIGNING_DIR/unlock")" "$keychain"
if [[ -s "$MODA_SIGNING_DIR/cert.pem" ]]; then
    cp "$MODA_SIGNING_DIR/cert.pem" "$certificate"
else
    security find-certificate -c "$MODA_SIGNING_CERT_NAME" -p "$keychain" > "$certificate"
fi
sudo -n security add-trusted-cert -d -r trustRoot -p codeSign -k /Library/Keychains/System.keychain "$certificate"
security find-identity -v -p codesigning "$keychain" | grep -Fi "$identity" >/dev/null
