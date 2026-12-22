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

cert_p12_b64="${CERT_P12_BASE64:-${APPLE_CERTIFICATE_P12_BASE64:-}}"
cert_p12_pw="${CERT_P12_PASSWORD:-${APPLE_CERTIFICATE_PASSWORD:-}}"
sparkle_key="${SPARKLE_KEY:-${SPARKLE_PRIVATE_KEY:-}}"
signing_cert_sha256="${SIGNING_CERT_SHA256:-${MODA_SIGNING_CERT_SHA256:-}}"

: "${sparkle_key:?缺少更新签名密钥}"

mkdir -p "$MODA_SIGNING_DIR"
chmod 700 "$MODA_SIGNING_DIR"
keychain="$MODA_SIGNING_DIR/${MODA_APP_NAME}.keychain-db"
public_cer="$MODA_SIGNING_DIR/public.cer"
p12_file="$MODA_SIGNING_DIR/identity.p12"
prepared_ok=false
cleanup() {
    rm -f -- "$public_cer" "$p12_file"
    if [[ "$prepared_ok" != true ]]; then
        if [[ -f "$keychain" ]]; then
            /usr/bin/security lock-keychain "$keychain" >/dev/null 2>&1 || true
            /usr/bin/security delete-keychain "$keychain" >/dev/null 2>&1 || true
            rm -f -- "$keychain"
        fi
        rm -f -- \
            "$MODA_SIGNING_DIR/unlock" \
            "$MODA_SIGNING_DIR/cert.pem" \
            "$MODA_SIGNING_DIR/identity.sha1" \
            "$MODA_SIGNING_DIR/sparkle.ed25519"
    fi
}
trap cleanup EXIT

printf '%s' "$sparkle_key" > "$MODA_SIGNING_DIR/sparkle.ed25519"

if [[ -z "${KEYCHAIN_BASE64:-}" && -n "$cert_p12_b64" ]]; then
    : "${cert_p12_pw:?缺少 .p12 证书密码}"
    : "${signing_cert_sha256:?缺少正式签名证书 SHA-256 指纹}"

    expected=$(printf '%s' "$signing_cert_sha256" | tr -d ':[:space:]' | tr '[:lower:]' '[:upper:]')
    if [[ ! "$expected" =~ ^[A-F0-9]{64}$ ]]; then
        echo "正式签名证书 SHA-256 指纹格式无效。" >&2
        exit 1
    fi

    keychain_pw=$(/usr/bin/openssl rand -hex 32)
    printf '%s' "$keychain_pw" > "$MODA_SIGNING_DIR/unlock"
    printf '%s' "$cert_p12_b64" | tr -d '[:space:]' | /usr/bin/base64 -D > "$p12_file"
    rm -f -- "$keychain"
    /usr/bin/security create-keychain -p "$keychain_pw" "$keychain"
    /usr/bin/security set-keychain-settings -lut 21600 "$keychain"
    /usr/bin/security unlock-keychain -p "$keychain_pw" "$keychain"
    /usr/bin/security import "$p12_file" -P "$cert_p12_pw" -T /usr/bin/codesign -T /usr/bin/security -t cert -f pkcs12 -k "$keychain"
    /usr/bin/security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$keychain_pw" "$keychain" >/dev/null
    rm -f -- "$p12_file"

    certs_pem=$(/usr/bin/security find-certificate -a -p "$keychain")
    identities_out=$(/usr/bin/security find-identity -p codesigning "$keychain")
    CERT_PEM_INPUT="$certs_pem" KEYCHAIN_IDENTITIES="$identities_out" EXPECTED_SHA256="$expected" \
        python3 - "$MODA_SIGNING_DIR/identity.sha1" "$MODA_SIGNING_DIR/cert.pem" <<'PY'
import os, re, subprocess, sys

sha1_out, cert_out = sys.argv[1:3]
certs = re.findall(
    r"-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----",
    os.environ["CERT_PEM_INPUT"],
    flags=re.DOTALL,
)
if not certs:
    raise SystemExit("临时钥匙串中未找到任何证书。")

def fp(pem: str, algo: str) -> str:
    out = subprocess.run(
        ["/usr/bin/openssl", "x509", "-noout", "-fingerprint", f"-{algo}"],
        input=pem, text=True, capture_output=True, check=True,
    ).stdout.strip()
    return re.sub(r"[:\s]", "", out.split("=", 1)[1]).upper()

expected = os.environ["EXPECTED_SHA256"]
matched = None
for pem in certs:
    if fp(pem, "sha256") == expected:
        matched = (pem, fp(pem, "sha1"))
        break
if matched is None:
    raise SystemExit("导入的 .p12 钥匙串中未找到与 SIGNING_CERT_SHA256 匹配的证书。")

pem, sha1 = matched
if not re.fullmatch(r"[0-9A-F]{40}", sha1):
    raise SystemExit("证书 SHA-1 指纹无效。")

m = re.search(rf'^\s*\d+\)\s+{re.escape(sha1)}\s+"[^"]*"(.*)$', os.environ["KEYCHAIN_IDENTITIES"], re.M | re.I)
if m is None:
    raise SystemExit("匹配的证书缺少可用的代码签名私钥身份。")
status = m.group(1).upper()
for forbidden in ("CSSMERR_TP_CERT_EXPIRED", "CSSMERR_TP_CERT_REVOKED", "CSSMERR_TP_CERT_NOT_VALID_YET"):
    if forbidden in status:
        raise SystemExit(f"签名证书状态异常（{forbidden}）。")

with open(sha1_out, "w", encoding="utf-8") as fh:
    fh.write(sha1 + "\n")
with open(cert_out, "w", encoding="utf-8") as fh:
    fh.write(pem + "\n")
PY
    /usr/bin/security lock-keychain "$keychain"
    prepared_ok=true
    exit 0
fi

: "${KEYCHAIN_BASE64:?缺少签名钥匙串}"
: "${KEYCHAIN_PASSWORD:?缺少钥匙串密码}"

require_sha256="${REQUIRE_SIGNING_CERT_SHA256:-true}"
if [[ "$require_sha256" != "false" ]]; then
    : "${signing_cert_sha256:?缺少正式签名证书 SHA-256 指纹}"
fi

printf '%s' "$KEYCHAIN_BASE64" | /usr/bin/base64 -D > "$keychain"
printf '%s' "$KEYCHAIN_PASSWORD" > "$MODA_SIGNING_DIR/unlock"

/usr/bin/security find-certificate -c "$MODA_SIGNING_CERT_NAME" -p "$keychain" > "$public_cer"

if [[ -n "$signing_cert_sha256" ]]; then
    expected=$(printf '%s' "$signing_cert_sha256" | tr -d ':[:space:]' | tr '[:lower:]' '[:upper:]')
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
prepared_ok=true
