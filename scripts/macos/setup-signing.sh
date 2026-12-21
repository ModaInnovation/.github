#!/bin/bash
set -euo pipefail
umask 077

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
moda_load_config

name="$MODA_SIGNING_CERT_NAME"
directory="$MODA_SIGNING_DIR"
keychain="$directory/${MODA_APP_NAME}.keychain-db"
mkdir -p "$directory"
work=$(mktemp -d "$directory/setup.XXXXXX")
trap 'rm -rf "$work"' EXIT

if [[ -e "$directory/identity.sha1" ]]; then
    echo "${MODA_APP_NAME} 已配置签名身份。请运行 ./build.sh。"
    exit 0
fi

if [[ ! -e "$keychain" ]]; then
    /usr/bin/openssl rand -hex 32 > "$directory/unlock"
    /usr/bin/security create-keychain -p "$(<"$directory/unlock")" "$keychain"
fi
/usr/bin/security unlock-keychain -p "$(<"$directory/unlock")" "$keychain"
trap '/usr/bin/security lock-keychain "$keychain"; rm -rf "$work"' EXIT

if ! /usr/bin/security find-certificate -c "$name" -p "$keychain" > "$work/cert.pem" 2>/dev/null; then
    /usr/bin/openssl req -new -x509 -newkey rsa:3072 -nodes -sha256 -days 7300 \
        -subj "/CN=$name" -addext 'basicConstraints=critical,CA:FALSE' \
        -addext 'keyUsage=critical,digitalSignature' -addext 'extendedKeyUsage=critical,codeSigning' \
        -keyout "$work/key.pem" -out "$work/cert.pem"
    /usr/bin/openssl rand -hex 32 > "$work/pass"
    /usr/bin/openssl pkcs12 -export -name "$name" -in "$work/cert.pem" -inkey "$work/key.pem" \
        -out "$work/identity.p12" -passout "file:$work/pass"
    /usr/bin/security import "$work/identity.p12" -f pkcs12 -P "$(<"$work/pass")" \
        -k "$keychain" -x -T /usr/bin/codesign
fi
/usr/bin/security set-key-partition-list -S apple-tool: -s -k "$(<"$directory/unlock")" "$keychain" >/dev/null

fingerprint=$(/usr/bin/openssl x509 -in "$work/cert.pem" -noout -fingerprint -sha1 | cut -d= -f2 | tr -d ':')
identities=$(/usr/bin/security find-identity -p codesigning "$keychain")
if ! grep -Fq "$fingerprint" <<< "$identities"; then
    echo "请检查构建钥匙串中 $name 对应的私钥。" >&2
    exit 1
fi
echo "$fingerprint" > "$work/identity.sha1"
mv "$work/identity.sha1" "$directory/identity.sha1"
echo "${MODA_APP_NAME} 本机签名身份已就绪。"
