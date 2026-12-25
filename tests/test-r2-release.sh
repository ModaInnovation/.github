#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
UPLOAD_SCRIPT="$ROOT_DIR/scripts/macos/upload-r2-release.sh"
VERIFY_SCRIPT="$ROOT_DIR/scripts/macos/verify-distribution.sh"

TMP_DIR=$(mktemp -d)
cleanup() {
    if [[ -n "${MOCK_PID:-}" ]]; then
        kill "$MOCK_PID" 2>/dev/null || true
        wait "$MOCK_PID" 2>/dev/null || true
    fi
    rm -rf -- "$TMP_DIR"
}
trap cleanup EXIT

pass() {
    printf 'PASS: %s\n' "$1"
}

fail() {
    printf 'FAIL: %s\n' "$1" >&2
    exit 1
}

assert_eq() {
    local actual=$1 expected=$2 label=$3
    if [[ "$actual" != "$expected" ]]; then
        fail "$label (expected=[$expected], actual=[$actual])"
    fi
}

sha256_of() {
    shasum -a 256 "$1" | awk '{print tolower($1)}'
}

file_size() {
    stat -f %z "$1" 2>/dev/null || stat -c %s "$1"
}

ACCOUNT_ID="0123456789abcdef0123456789abcdef"

# --- Real ephemeral Ed25519 keypair helpers (Swift CryptoKit, matching Sparkle 2.11.0 format) ---
PRIV_KEY_FILE="$TMP_DIR/ed25519.priv"
ALT_PRIV_KEY_FILE="$TMP_DIR/ed25519-alt.priv"
PUB_KEY_B64=$(swift -e 'import Foundation
import CryptoKit
let k = Curve25519.Signing.PrivateKey()
try k.rawRepresentation.base64EncodedData().write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
print(k.publicKey.rawRepresentation.base64EncodedString())' "$PRIV_KEY_FILE")
ALT_PUB_KEY_B64=$(swift -e 'import Foundation
import CryptoKit
let k = Curve25519.Signing.PrivateKey()
try k.rawRepresentation.base64EncodedData().write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
print(k.publicKey.rawRepresentation.base64EncodedString())' "$ALT_PRIV_KEY_FILE")

sign_file_ed25519() {
    local priv_file=$1 target_file=$2
    swift -e 'import Foundation
import CryptoKit
let seed = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
let key = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(base64Encoded: seed)!)
let payload = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2]))
let sig = try key.signature(for: payload)
print(sig.base64EncodedString())' "$priv_file" "$target_file"
}

sign_feed_xml() {
    local priv_file=$1 src_xml=$2 dst_xml=$3
    swift -e 'import Foundation
import CryptoKit
let seed = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
let key = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(base64Encoded: seed)!)
let xmlData = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2]))
let sig = try key.signature(for: xmlData).base64EncodedString()
var out = xmlData
let comment = "<!-- sparkle-signatures:\nedSignature: \(sig)\nlength: \(xmlData.count)\n-->\n"
out.append(Data(comment.utf8))
try out.write(to: URL(fileURLWithPath: CommandLine.arguments[3]))' "$priv_file" "$src_xml" "$dst_xml"
}

# --- Fixtures ---
RELEASE_DIR="$TMP_DIR/release"
mkdir -p "$RELEASE_DIR"
DMG="$RELEASE_DIR/modaBar-0.17.1-arm64.dmg"
printf 'fake-dmg-payload-for-modabar-0.17.1-binary' > "$DMG"
DMG_SHA=$(sha256_of "$DMG")
DMG_SIZE=$(file_size "$DMG")
DMG_EDSIG=$(sign_file_ed25519 "$PRIV_KEY_FILE" "$DMG")
PUBLISHED_AT="2026-12-21T10:30:00Z"

APPCAST="$RELEASE_DIR/appcast.xml"
cat > "$APPCAST" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>modaBar</title>
    <sparkle:bundleIdentifier>com.modainnovation.modabar</sparkle:bundleIdentifier>
    <item>
      <title>modaBar 0.17.1</title>
      <sparkle:version>42</sparkle:version>
      <sparkle:shortVersionString>0.17.1</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>15.0</sparkle:minimumSystemVersion>
      <enclosure url="https://github.com/ModaInnovation/modabar/releases/download/v0.17.1/modaBar-0.17.1-arm64.dmg" length="${DMG_SIZE}" type="application/octet-stream" sparkle:edSignature="${DMG_EDSIG}"/>
    </item>
  </channel>
</rss>
EOF
ORIG_APPCAST_SHA=$(sha256_of "$APPCAST")

# --- Test 1: dry-run generates .sha256, latest.json, rewrites unsigned appcast.xml without mutating original ---
STAGING_1="$TMP_DIR/staging1"
DRY_OUT=$(GITHUB_REPOSITORY="ModaInnovation/modaBar" bash "$UPLOAD_SCRIPT" \
    --tag v0.17.1 \
    --dmg "$DMG" \
    --published-at "$PUBLISHED_AT" \
    --staging-dir "$STAGING_1" \
    --dry-run)

[[ "$(sha256_of "$APPCAST")" == "$ORIG_APPCAST_SHA" ]] || fail "original appcast.xml was modified"
[[ -f "$STAGING_1/modaBar-0.17.1-arm64.dmg.sha256" ]] || fail "missing generated .sha256"
assert_eq "$(cat "$STAGING_1/modaBar-0.17.1-arm64.dmg.sha256")" "${DMG_SHA}  modaBar-0.17.1-arm64.dmg" "generated sha256 content"

assert_eq "$(jq -r '.app' "$STAGING_1/latest.json")" "modabar" "latest.json app"
assert_eq "$(jq -r '.tag' "$STAGING_1/latest.json")" "v0.17.1" "latest.json tag"
assert_eq "$(jq -r '.version' "$STAGING_1/latest.json")" "0.17.1" "latest.json version"
assert_eq "$(jq -r '.asset' "$STAGING_1/latest.json")" "modaBar-0.17.1-arm64.dmg" "latest.json asset"
assert_eq "$(jq -r '.url' "$STAGING_1/latest.json")" "https://dl.modainnovation.com/modabar/v0.17.1/modaBar-0.17.1-arm64.dmg" "latest.json url"
assert_eq "$(jq -r '.sha256' "$STAGING_1/latest.json")" "$DMG_SHA" "latest.json sha256"
assert_eq "$(jq -r '.size | type' "$STAGING_1/latest.json")" "number" "latest.json size type"
assert_eq "$(jq -r '.size' "$STAGING_1/latest.json")" "$DMG_SIZE" "latest.json size value"
assert_eq "$(jq -r '.publishedAt' "$STAGING_1/latest.json")" "$PUBLISHED_AT" "latest.json publishedAt"

assert_eq "$(xmllint --nonet --xpath 'string(/rss/channel/item[1]/enclosure/@url)' "$STAGING_1/appcast.xml")" \
    "https://dl.modainnovation.com/modabar/v0.17.1/modaBar-0.17.1-arm64.dmg" "rewritten appcast enclosure url"
assert_eq "$(xmllint --nonet --xpath 'string(/rss/channel/item[1]/enclosure/@*[local-name()="edSignature"])' "$STAGING_1/appcast.xml")" \
    "$DMG_EDSIG" "preserved sparkle:edSignature"
assert_eq "$(xmllint --nonet --xpath 'string(/rss/channel/item[1]/enclosure/@length)' "$STAGING_1/appcast.xml")" \
    "$DMG_SIZE" "preserved enclosure length"

ORDER=$(printf '%s\n' "$DRY_OUT" | sed -n 's|^\[dry-run\] #[0-9]* PUT .*/objects/\([^ ]*\).*|\1|p' | paste -sd ',' -)
assert_eq "$ORDER" \
    "modabar/v0.17.1/modaBar-0.17.1-arm64.dmg,modabar/v0.17.1/modaBar-0.17.1-arm64.dmg.sha256,modabar/appcast.xml,modabar/latest.json" \
    "dry-run upload order"
pass "dry-run generates sha256, latest.json, rewrites unsigned appcast.xml and preserves EdDSA signature"

# --- Test 2: pre-signed appcast-r2.xml preserved byte-for-byte; rewriting signed feed rejected ---
UNSIGNED_R2_APPCAST="$TMP_DIR/appcast-r2-unsigned.xml"
SIGNED_R2_APPCAST="$TMP_DIR/appcast-r2-signed.xml"
cat > "$UNSIGNED_R2_APPCAST" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>modaBar</title>
    <sparkle:bundleIdentifier>com.modainnovation.modabar</sparkle:bundleIdentifier>
    <item>
      <title>modaBar 0.17.1</title>
      <sparkle:version>42</sparkle:version>
      <sparkle:shortVersionString>0.17.1</sparkle:shortVersionString>
      <enclosure url="https://dl.modainnovation.com/modabar/v0.17.1/modaBar-0.17.1-arm64.dmg" length="${DMG_SIZE}" type="application/octet-stream" sparkle:edSignature="${DMG_EDSIG}"/>
    </item>
  </channel>
</rss>
EOF
sign_feed_xml "$PRIV_KEY_FILE" "$UNSIGNED_R2_APPCAST" "$SIGNED_R2_APPCAST"
SIGNED_R2_SHA=$(sha256_of "$SIGNED_R2_APPCAST")
STAGING_SIGNED="$TMP_DIR/staging-signed"
bash "$UPLOAD_SCRIPT" --slug modabar --tag v0.17.1 --dmg "$DMG" --appcast "$SIGNED_R2_APPCAST" --staging-dir "$STAGING_SIGNED" --dry-run >/dev/null
assert_eq "$(sha256_of "$STAGING_SIGNED/appcast.xml")" "$SIGNED_R2_SHA" "pre-signed appcast-r2.xml must be copied byte-for-byte"

# Auto-detect prefers appcast-r2.xml over appcast.xml in the same directory
AUTO_R2_DIR="$TMP_DIR/auto-r2"
mkdir -p "$AUTO_R2_DIR"
cp "$DMG" "$AUTO_R2_DIR/modaBar-0.17.1-arm64.dmg"
cp "$APPCAST" "$AUTO_R2_DIR/appcast.xml"
cp "$SIGNED_R2_APPCAST" "$AUTO_R2_DIR/appcast-r2.xml"
STAGING_AUTO="$TMP_DIR/staging-auto"
bash "$UPLOAD_SCRIPT" --slug modabar --tag v0.17.1 --dmg "$AUTO_R2_DIR/modaBar-0.17.1-arm64.dmg" --staging-dir "$STAGING_AUTO" --dry-run >/dev/null
assert_eq "$(sha256_of "$STAGING_AUTO/appcast.xml")" "$SIGNED_R2_SHA" "auto-detect should pick appcast-r2.xml"

# Signed GitHub-URL feed must be rejected instead of silently tampered with
for sig_variant in attr comment elem; do
    SIGNED_GH="$TMP_DIR/signed-gh-${sig_variant}.xml"
    case "$sig_variant" in
        attr)
            sed 's|<rss version="2.0"|<rss version="2.0" sparkle:edSignature="FEED_SIG_ATTR=="|' "$APPCAST" > "$SIGNED_GH"
            ;;
        comment)
            sign_feed_xml "$PRIV_KEY_FILE" "$APPCAST" "$SIGNED_GH"
            ;;
        elem)
            sed 's|<title>modaBar</title>|<title>modaBar</title><sparkle:feedSignature>FEED_SIG_ELEM==</sparkle:feedSignature>|' "$APPCAST" > "$SIGNED_GH"
            ;;
    esac
    if bash "$UPLOAD_SCRIPT" --slug modabar --tag v0.17.1 --dmg "$DMG" --appcast "$SIGNED_GH" --dry-run >/dev/null 2>&1; then
        fail "expected signed feed ($sig_variant) rewriting to be rejected"
    fi
done
pass "pre-signed appcast-r2.xml preserved byte-for-byte and signed feed rewriting rejected"

# --- Test 3: multi-item unsigned appcast only rewrites matching version ---
MULTI_APPCAST="$TMP_DIR/multi-appcast.xml"
cat > "$MULTI_APPCAST" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>modaBar</title>
    <item>
      <title>modaBar 0.17.1</title>
      <sparkle:shortVersionString>0.17.1</sparkle:shortVersionString>
      <enclosure url="https://github.com/ModaInnovation/modabar/releases/download/v0.17.1/modaBar-0.17.1-arm64.dmg" length="${DMG_SIZE}" type="application/octet-stream" sparkle:edSignature="NEW_SIG=="/>
    </item>
    <item>
      <title>modaBar 0.17.0</title>
      <sparkle:shortVersionString>0.17.0</sparkle:shortVersionString>
      <enclosure url="https://github.com/ModaInnovation/modabar/releases/download/v0.17.0/modaBar-0.17.0-arm64.dmg" length="999" type="application/octet-stream" sparkle:edSignature="OLD_SIG=="/>
    </item>
  </channel>
</rss>
EOF
STAGING_2="$TMP_DIR/staging2"
bash "$UPLOAD_SCRIPT" --slug modabar --tag v0.17.1 --dmg "$DMG" --appcast "$MULTI_APPCAST" --staging-dir "$STAGING_2" --dry-run >/dev/null
assert_eq "$(xmllint --nonet --xpath 'string(/rss/channel/item[1]/enclosure/@url)' "$STAGING_2/appcast.xml")" \
    "https://dl.modainnovation.com/modabar/v0.17.1/modaBar-0.17.1-arm64.dmg" "multi-item updated first enclosure"
assert_eq "$(xmllint --nonet --xpath 'string(/rss/channel/item[2]/enclosure/@url)' "$STAGING_2/appcast.xml")" \
    "https://github.com/ModaInnovation/modabar/releases/download/v0.17.0/modaBar-0.17.0-arm64.dmg" "multi-item kept older enclosure"
assert_eq "$(xmllint --nonet --xpath 'string(/rss/channel/item[2]/enclosure/@*[local-name()="edSignature"])' "$STAGING_2/appcast.xml")" \
    "OLD_SIG==" "multi-item kept older signature"
pass "multi-item unsigned appcast rewrites only target version"

# --- Test 4: input validation & GITHUB_ACTIONS CLOUDFLARE_API_BASE_URL locking ---
CUSTOM_SHA_DIR="$TMP_DIR/custom-sha"
mkdir -p "$CUSTOM_SHA_DIR"
cp "$DMG" "$CUSTOM_SHA_DIR/modaBar-0.17.1-arm64.dmg"
printf '%s  modaBar-0.17.1-arm64.dmg\n' "$DMG_SHA" > "$CUSTOM_SHA_DIR/modaBar-0.17.1-arm64.dmg.sha256"
bash "$UPLOAD_SCRIPT" --slug modabar --tag v0.17.1 --dmg "$CUSTOM_SHA_DIR/modaBar-0.17.1-arm64.dmg" --dry-run >/dev/null
printf '%s  modaBar-0.17.1-arm64.dmg\n' "0000000000000000000000000000000000000000000000000000000000000000" > "$CUSTOM_SHA_DIR/modaBar-0.17.1-arm64.dmg.sha256"
if bash "$UPLOAD_SCRIPT" --slug modabar --tag v0.17.1 --dmg "$CUSTOM_SHA_DIR/modaBar-0.17.1-arm64.dmg" --dry-run >/dev/null 2>&1; then
    fail "expected mismatched .sha256 to fail"
fi
if bash "$UPLOAD_SCRIPT" --bucket "moda.releases" --slug modabar --tag v0.17.1 --dmg "$DMG" --dry-run >/dev/null 2>&1; then
    fail "expected dotted bucket name to fail"
fi
if bash "$UPLOAD_SCRIPT" --slug modabar --tag "." --dmg "$DMG" --dry-run >/dev/null 2>&1; then
    fail "expected tag='.' to fail"
fi
if CLOUDFLARE_ACCOUNT_ID="not-hex" CLOUDFLARE_R2_API_TOKEN="tok" \
    bash "$UPLOAD_SCRIPT" --slug modabar --tag v0.17.1 --dmg "$DMG" >/dev/null 2>&1; then
    fail "expected invalid account ID to fail"
fi
if CLOUDFLARE_ACCOUNT_ID="$ACCOUNT_ID" CLOUDFLARE_R2_API_TOKEN=$'tok\r\nInjected: 1' \
    bash "$UPLOAD_SCRIPT" --slug modabar --tag v0.17.1 --dmg "$DMG" >/dev/null 2>&1; then
    fail "expected newline in token to fail"
fi

# [H3] GITHUB_ACTIONS=true locks CLOUDFLARE_API_BASE_URL to https://api.cloudflare.com/client/v4
if GITHUB_ACTIONS=true CLOUDFLARE_API_BASE_URL="https://evil.example.com/client/v4" MODA_R2_TEST_ALLOW_LOOPBACK_API="" \
    bash "$UPLOAD_SCRIPT" --slug modabar --tag v0.17.1 --dmg "$DMG" --dry-run >/dev/null 2>&1; then
    fail "expected custom HTTPS CLOUDFLARE_API_BASE_URL to be rejected under GITHUB_ACTIONS=true"
fi
if GITHUB_ACTIONS=true MODA_R2_TEST_ALLOW_LOOPBACK_API="" \
    bash "$UPLOAD_SCRIPT" --api-base-url "http://127.0.0.1:18080/client/v4" --slug modabar --tag v0.17.1 --dmg "$DMG" --dry-run >/dev/null 2>&1; then
    fail "expected loopback API URL without explicit test flag to be rejected under GITHUB_ACTIONS=true"
fi
if GITHUB_ACTIONS=true MODA_R2_TEST_ALLOW_LOOPBACK_API="true" \
    bash "$UPLOAD_SCRIPT" --api-base-url "https://evil.example.com/client/v4" --slug modabar --tag v0.17.1 --dmg "$DMG" --dry-run >/dev/null 2>&1; then
    fail "expected remote HTTPS API URL to remain rejected even when loopback test flag is set"
fi
GITHUB_ACTIONS=true CLOUDFLARE_API_BASE_URL="https://api.cloudflare.com/client/v4" MODA_R2_TEST_ALLOW_LOOPBACK_API="" \
    bash "$UPLOAD_SCRIPT" --slug modabar --tag v0.17.1 --dmg "$DMG" --dry-run >/dev/null

# Proxy base URL exact locking: always reject external domains, query/fragment/double-slash,
# and require MODA_R2_TEST_ALLOW_LOOPBACK_API=1/true unconditionally (even outside GITHUB_ACTIONS) for loopback
for bad_proxy in \
    "https://evil.example.com/internal/r2" \
    "https://notify.modainnovation.com.evil.com/internal/r2" \
    "https://notify.modainnovation.com@evil.com/internal/r2" \
    "https://notify.modainnovation.com/internal/r2/extra" \
    "https://notify.modainnovation.com/internal/r2?x=1" \
    "https://notify.modainnovation.com/internal/r2#frag" \
    "https://notify.modainnovation.com/internal/r2//" \
    "https://notify.modainnovation.com/other" \
    "http://notify.modainnovation.com/internal/r2" \
    "http://127.0.0.1/internal/r2" \
    "http://localhost:18080/internal/r2" \
    "http://127.0.0.1:18080@evil.com/internal/r2" \
    "http://127.0.0.1:18080/internal/r2?x=1" \
    "http://127.0.0.1:18080/internal/r2#frag" \
    "http://127.0.0.1:18080/internal/r2//" \
    "http://127.0.0.1:18080/internal//r2"; do
    if GITHUB_ACTIONS=true MODA_R2_UPLOAD_TOKEN="tok_proxy" MODA_R2_UPLOAD_PROXY_URL="$bad_proxy" MODA_R2_TEST_ALLOW_LOOPBACK_API="" \
        bash "$UPLOAD_SCRIPT" --slug modabar --tag v0.17.1 --dmg "$DMG" --dry-run >/dev/null 2>&1; then
        fail "expected proxy URL to be rejected under GITHUB_ACTIONS=true: $bad_proxy"
    fi
    if GITHUB_ACTIONS=true MODA_R2_UPLOAD_TOKEN="tok_proxy" MODA_R2_UPLOAD_PROXY_URL="$bad_proxy" MODA_R2_TEST_ALLOW_LOOPBACK_API="1" \
        bash "$UPLOAD_SCRIPT" --slug modabar --tag v0.17.1 --dmg "$DMG" --dry-run >/dev/null 2>&1; then
        fail "expected proxy URL to remain rejected even with loopback flag: $bad_proxy"
    fi
    if GITHUB_ACTIONS="" MODA_R2_UPLOAD_TOKEN="tok_proxy" MODA_R2_UPLOAD_PROXY_URL="$bad_proxy" MODA_R2_TEST_ALLOW_LOOPBACK_API="1" \
        bash "$UPLOAD_SCRIPT" --slug modabar --tag v0.17.1 --dmg "$DMG" --dry-run >/dev/null 2>&1; then
        fail "expected proxy URL to be rejected locally even with loopback flag: $bad_proxy"
    fi
done
if GITHUB_ACTIONS=true MODA_R2_UPLOAD_TOKEN="tok_proxy" MODA_R2_UPLOAD_PROXY_URL="http://127.0.0.1:18080/internal/r2" MODA_R2_TEST_ALLOW_LOOPBACK_API="" \
    bash "$UPLOAD_SCRIPT" --slug modabar --tag v0.17.1 --dmg "$DMG" --dry-run >/dev/null 2>&1; then
    fail "expected loopback proxy URL without test flag to be rejected under GITHUB_ACTIONS=true"
fi
if GITHUB_ACTIONS="" MODA_R2_UPLOAD_TOKEN="tok_proxy" MODA_R2_UPLOAD_PROXY_URL="http://127.0.0.1:18080/internal/r2" MODA_R2_TEST_ALLOW_LOOPBACK_API="" \
    bash "$UPLOAD_SCRIPT" --slug modabar --tag v0.17.1 --dmg "$DMG" --dry-run >/dev/null 2>&1; then
    fail "expected loopback proxy URL without test flag to be rejected outside GITHUB_ACTIONS"
fi
if MODA_R2_UPLOAD_TOKEN=$'tok\r\nInjected: 1' \
    bash "$UPLOAD_SCRIPT" --slug modabar --tag v0.17.1 --dmg "$DMG" --dry-run >/dev/null 2>&1; then
    fail "expected newline in MODA_R2_UPLOAD_TOKEN to fail"
fi
PROXY_DRY_OUT=$(GITHUB_ACTIONS=true MODA_R2_UPLOAD_TOKEN="tok_proxy" MODA_R2_UPLOAD_PROXY_URL="https://notify.modainnovation.com/internal/r2/" MODA_R2_TEST_ALLOW_LOOPBACK_API="" \
    bash "$UPLOAD_SCRIPT" --slug modabar --tag v0.17.1 --dmg "$DMG" --dry-run)
PROXY_DRY_ORDER=$(printf '%s\n' "$PROXY_DRY_OUT" | sed -n 's|^\[dry-run\] #[0-9]* PUT https://notify\.modainnovation\.com/internal/r2/\([^ ]*\).*|\1|p' | paste -sd ',' -)
assert_eq "$PROXY_DRY_ORDER" \
    "modabar/v0.17.1/modaBar-0.17.1-arm64.dmg,modabar/v0.17.1/modaBar-0.17.1-arm64.dmg.sha256,modabar/appcast.xml,modabar/latest.json" \
    "proxy dry-run upload order"
GITHUB_ACTIONS=true MODA_R2_UPLOAD_TOKEN="tok_proxy" MODA_R2_UPLOAD_PROXY_URL="http://127.0.0.1:18080/internal/r2" MODA_R2_TEST_ALLOW_LOOPBACK_API="1" \
    bash "$UPLOAD_SCRIPT" --slug modabar --tag v0.17.1 --dmg "$DMG" --dry-run >/dev/null
GITHUB_ACTIONS="" MODA_R2_UPLOAD_TOKEN="tok_proxy" MODA_R2_UPLOAD_PROXY_URL="http://127.0.0.1:18080/internal/r2" MODA_R2_TEST_ALLOW_LOOPBACK_API="1" \
    bash "$UPLOAD_SCRIPT" --slug modabar --tag v0.17.1 --dmg "$DMG" --dry-run >/dev/null
pass "input validations, CLOUDFLARE_API_BASE_URL lock, and R2 upload proxy URL exact lock pass"

# --- Test 5: real HTTP upload against mock R2 REST API ---
SPECIAL_DIR="$TMP_DIR/special"
mkdir -p "$SPECIAL_DIR"
SPECIAL_DMG="$SPECIAL_DIR/modaBar 0.17.1+test.dmg"
printf 'special-dmg-content' > "$SPECIAL_DMG"
SPECIAL_DMG_SHA=$(sha256_of "$SPECIAL_DMG")
SPECIAL_APPCAST="$SPECIAL_DIR/appcast.xml"
cat > "$SPECIAL_APPCAST" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>modaBar</title>
    <item>
      <sparkle:shortVersionString>0.17.1</sparkle:shortVersionString>
      <enclosure url="https://github.com/ModaInnovation/modabar/releases/download/v0.17.1/modaBar%200.17.1%2Btest.dmg" length="19" type="application/octet-stream" sparkle:edSignature="SIG_SPECIAL=="/>
    </item>
  </channel>
</rss>
EOF

LOG_FILE="$TMP_DIR/requests.jsonl"
PORT_FILE="$TMP_DIR/mock.port"
MOCK_MODE_FILE="$TMP_DIR/mock.mode"
printf 'normal' > "$MOCK_MODE_FILE"

python3 - "$LOG_FILE" "$PORT_FILE" "$MOCK_MODE_FILE" <<'PY' &
import hashlib, json, os, socketserver, sys, urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

log_path, port_path, mode_path = sys.argv[1:4]
stored_sizes = {}

class Handler(BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        return

    def _record(self, method, length=0, body_sha="", body=b""):
        rec = {
            "method": method,
            "path": self.path,
            "authorization": self.headers.get("Authorization", ""),
            "content_type": self.headers.get("Content-Type", ""),
            "cache_control": self.headers.get("Cache-Control", ""),
            "size": length,
            "body_sha256": body_sha,
            "body": body.decode("utf-8", errors="replace") if method == "PUT" and not self.path.endswith(".dmg") else "",
        }
        with open(log_path, "a", encoding="utf-8") as fh:
            fh.write(json.dumps(rec) + "\n")

    def do_PUT(self):
        length = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(length)
        digest = hashlib.sha256(body).hexdigest()
        self._record("PUT", length, digest, body)
        with open(mode_path, "r", encoding="utf-8") as fh:
            mode = fh.read().strip()

        if self.path.startswith("/internal/r2/"):
            subkey = urllib.parse.unquote(self.path[len("/internal/r2/"):])
            if mode in ("proxy_fail_401", "proxy_fail_403_huge", "proxy_fail_411", "proxy_fail_413"):
                code_map = {
                    "proxy_fail_401": (401, b"ERR_401_UNAUTHORIZED"),
                    "proxy_fail_403_huge": (403, ("ERR_403_HEAD_" + ("Y" * 1200) + "_403_TAIL_DO_NOT_LEAK").encode()),
                    "proxy_fail_411": (411, b"ERR_411_LENGTH_REQUIRED"),
                    "proxy_fail_413": (413, b"ERR_413_PAYLOAD_TOO_LARGE"),
                }
                status_code, payload = code_map[mode]
                self.send_response(status_code)
                self.send_header("Content-Type", "text/plain")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)
                return
            if mode == "proxy_fail_500_huge":
                payload = ("ERR_500_HEAD_" + ("Z" * 1200) + "_500_TAIL_DO_NOT_LEAK").encode()
                self.send_response(500)
                self.send_header("Content-Type", "text/plain")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)
                return
            if mode == "proxy_fail_appcast" and self.path.endswith("/appcast.xml"):
                payload = b"ERR_APPCAST_REJECTED"
                self.send_response(403)
                self.send_header("Content-Type", "text/plain")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)
                return
            if mode == "proxy_non_json":
                payload = b"<html>ok</html>"
                self.send_response(200)
                self.send_header("Content-Type", "text/html")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)
                return
            if mode == "proxy_ok_string":
                payload = json.dumps({"ok": "true", "key": subkey, "size": length, "etag": digest[:16]}).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)
                return
            if mode == "proxy_ok_false":
                payload = json.dumps({"ok": False, "error": "prefix forbidden"}).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)
                return
            if mode == "proxy_bad_size":
                payload = json.dumps({"ok": True, "key": subkey, "size": length + 1, "etag": digest[:16]}).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)
                return
            if mode == "proxy_bad_key":
                payload = json.dumps({"ok": True, "key": "otherapp/latest.json", "size": length, "etag": digest[:16]}).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)
                return
            payload = json.dumps({"ok": True, "key": subkey, "size": length, "etag": digest[:16]}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
            return

        if mode == "fail_dmg" and self.path.endswith(".dmg"):
            payload = json.dumps({"success": False, "errors": [{"code": 500, "message": "boom"}]}).encode()
            self.send_response(500)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
            return
        if mode == "fail_huge_body":
            payload = ("ERR_HEAD_" + ("X" * 1200) + "_TAIL_MARKER_DO_NOT_LEAK").encode()
            self.send_response(500)
            self.send_header("Content-Type", "text/plain")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
            return
        if mode == "success_false":
            payload = json.dumps({"success": False, "errors": [{"code": 1000, "message": "denied"}]}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
            return
        stored_sizes[self.path] = length
        if mode == "head_fallback":
            payload = json.dumps({"success": True, "errors": [], "messages": [], "result": {}}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
            return
        payload = json.dumps({"success": True, "errors": [], "messages": [], "result": {"etag": digest[:16], "size": length}}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("ETag", f'"{digest[:16]}"')
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def do_HEAD(self):
        self._record("HEAD")
        if self.path.startswith("/internal/r2/"):
            self.send_response(405)
            self.end_headers()
            return
        if self.path not in stored_sizes:
            self.send_response(404)
            self.end_headers()
            return
        self.send_response(200)
        self.send_header("Content-Length", str(stored_sizes[self.path]))
        self.send_header("ETag", '"head-verified"')
        self.end_headers()

class LocalThreadingHTTPServer(ThreadingHTTPServer):
    def server_bind(self):
        socketserver.TCPServer.server_bind(self)
        self.server_name = "127.0.0.1"
        self.server_port = self.server_address[1]

server = LocalThreadingHTTPServer(("127.0.0.1", 0), Handler)
tmp_port_path = port_path + ".tmp"
with open(tmp_port_path, "w", encoding="utf-8") as fh:
    fh.write(str(server.server_address[1]))
os.replace(tmp_port_path, port_path)
server.serve_forever()
PY
MOCK_PID=$!

for _ in $(seq 1 100); do [[ -s "$PORT_FILE" ]] && break; sleep 0.1; done
[[ -s "$PORT_FILE" ]] || fail "mock HTTP server failed to write port file"
MOCK_PORT=$(cat "$PORT_FILE")
MOCK_API="http://127.0.0.1:${MOCK_PORT}/client/v4"

# 5a: normal upload with special chars + CLOUDFLARE_API_TOKEN fallback + trailing slash
: > "$LOG_FILE"
MODA_R2_TEST_ALLOW_LOOPBACK_API="true" \
CLOUDFLARE_ACCOUNT_ID="$ACCOUNT_ID" \
CLOUDFLARE_API_TOKEN="tok_fallback" \
bash "$UPLOAD_SCRIPT" \
    --api-base-url "$MOCK_API" \
    --bucket "moda-releases" \
    --public-base-url "https://dl.modainnovation.com/" \
    --slug "ModaBar" \
    --tag "v0.17.1" \
    --dmg "$SPECIAL_DMG" \
    --appcast "$SPECIAL_APPCAST" \
    --published-at "$PUBLISHED_AT" >/dev/null

python3 - "$LOG_FILE" "$ACCOUNT_ID" "$SPECIAL_DMG_SHA" <<'PY'
import json, sys

with open(sys.argv[1], encoding="utf-8") as fh:
    reqs = [json.loads(line) for line in fh if line.strip()]
account_id, dmg_sha = sys.argv[2], sys.argv[3]

assert len(reqs) == 4, f"expected 4 PUT requests, got {len(reqs)}: {reqs}"
base = f"/client/v4/accounts/{account_id}/r2/buckets/moda-releases/objects"
expected = [
    (f"{base}/modabar/v0.17.1/modaBar%200.17.1%2Btest.dmg", "application/x-apple-diskimage", "public, max-age=31536000, immutable"),
    (f"{base}/modabar/v0.17.1/modaBar%200.17.1%2Btest.dmg.sha256", "text/plain; charset=utf-8", "public, max-age=31536000, immutable"),
    (f"{base}/modabar/appcast.xml", "application/xml; charset=utf-8", "public, max-age=60, stale-while-revalidate=300"),
    (f"{base}/modabar/latest.json", "application/json; charset=utf-8", "public, max-age=60, stale-while-revalidate=300"),
]
for req, (path, ct, cc) in zip(reqs, expected):
    assert req["method"] == "PUT", req
    assert req["path"] == path, (req["path"], path)
    assert "%2F" not in req["path"] and "%2f" not in req["path"], req["path"]
    assert req["authorization"] == "Bearer tok_fallback", req["authorization"]
    assert req["content_type"] == ct, (req["content_type"], ct)
    assert req["cache_control"] == cc, (req["cache_control"], cc)
assert reqs[0]["body_sha256"] == dmg_sha
assert 'url="https://dl.modainnovation.com/modabar/v0.17.1/modaBar%200.17.1%2Btest.dmg"' in reqs[2]["body"], reqs[2]["body"]
assert 'sparkle:edSignature="SIG_SPECIAL=="' in reqs[2]["body"], reqs[2]["body"]
latest = json.loads(reqs[3]["body"])
assert latest["app"] == "modabar" and latest["tag"] == "v0.17.1" and latest["version"] == "0.17.1", latest
assert latest["url"] == "https://dl.modainnovation.com/modabar/v0.17.1/modaBar%200.17.1%2Btest.dmg", latest
assert latest["sha256"] == dmg_sha and isinstance(latest["size"], int) and latest["size"] == 19, latest
PY
pass "mock R2 upload verifies order, raw slashes, segment encoding, headers, payloads, and fallback token"

# 5b: HEAD verification fallback when PUT omits ETag and size
: > "$LOG_FILE"
printf 'head_fallback' > "$MOCK_MODE_FILE"
MODA_R2_TEST_ALLOW_LOOPBACK_API="true" \
CLOUDFLARE_ACCOUNT_ID="$ACCOUNT_ID" \
CLOUDFLARE_R2_API_TOKEN="tok_r2" \
bash "$UPLOAD_SCRIPT" \
    --api-base-url "$MOCK_API" \
    --slug "modabar" \
    --tag "v0.17.1" \
    --dmg "$DMG" >/dev/null
python3 - "$LOG_FILE" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    reqs = [json.loads(line) for line in fh if line.strip()]
methods = [(r["method"], r["path"].split("/objects/", 1)[1]) for r in reqs]
assert methods == [
    ("PUT", "modabar/v0.17.1/modaBar-0.17.1-arm64.dmg"),
    ("HEAD", "modabar/v0.17.1/modaBar-0.17.1-arm64.dmg"),
    ("PUT", "modabar/v0.17.1/modaBar-0.17.1-arm64.dmg.sha256"),
    ("HEAD", "modabar/v0.17.1/modaBar-0.17.1-arm64.dmg.sha256"),
    ("PUT", "modabar/appcast.xml"),
    ("HEAD", "modabar/appcast.xml"),
    ("PUT", "modabar/latest.json"),
    ("HEAD", "modabar/latest.json"),
], methods
assert all(r["authorization"] == "Bearer tok_r2" for r in reqs)
PY
pass "HEAD verification fallback runs when PUT omits ETag and size"

# 5c: atomicity — when PUT returns success:false, stops before uploading pointers
: > "$LOG_FILE"
printf 'success_false' > "$MOCK_MODE_FILE"
if MODA_R2_TEST_ALLOW_LOOPBACK_API="true" CLOUDFLARE_ACCOUNT_ID="$ACCOUNT_ID" CLOUDFLARE_R2_API_TOKEN="tok_r2" \
    bash "$UPLOAD_SCRIPT" --api-base-url "$MOCK_API" --slug "modabar" --tag "v0.17.1" --dmg "$DMG" >/dev/null 2>&1; then
    fail "expected success:false response to fail"
fi
python3 - "$LOG_FILE" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    reqs = [json.loads(line) for line in fh if line.strip()]
assert len(reqs) == 1 and reqs[0]["path"].endswith(".dmg"), reqs
PY
pass "upload aborts before pointers when DMG upload reports success=false"

# 5d: atomicity — when DMG upload returns HTTP 500, stops before uploading sha256/appcast/latest
: > "$LOG_FILE"
printf 'fail_dmg' > "$MOCK_MODE_FILE"
if MODA_R2_TEST_ALLOW_LOOPBACK_API="true" CLOUDFLARE_ACCOUNT_ID="$ACCOUNT_ID" CLOUDFLARE_R2_API_TOKEN="tok_r2" \
    bash "$UPLOAD_SCRIPT" --api-base-url "$MOCK_API" --slug "modabar" --tag "v0.17.1" --dmg "$DMG" >/dev/null 2>&1; then
    fail "expected HTTP 500 DMG upload to fail"
fi
python3 - "$LOG_FILE" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    reqs = [json.loads(line) for line in fh if line.strip()]
assert reqs and all(r["path"].endswith(".dmg") for r in reqs), reqs
PY
pass "upload aborts before pointers when DMG upload returns HTTP 500"

# 5e: [L3] R2 error response body is truncated to 500 bytes on stderr
printf 'fail_huge_body' > "$MOCK_MODE_FILE"
ERR_CAPTURE="$TMP_DIR/huge.stderr"
if MODA_R2_TEST_ALLOW_LOOPBACK_API="true" CLOUDFLARE_ACCOUNT_ID="$ACCOUNT_ID" CLOUDFLARE_R2_API_TOKEN="tok_r2" \
    bash "$UPLOAD_SCRIPT" --api-base-url "$MOCK_API" --slug "modabar" --tag "v0.17.1" --dmg "$DMG" >/dev/null 2>"$ERR_CAPTURE"; then
    fail "expected fail_huge_body to fail"
fi
grep -q 'ERR_HEAD_' "$ERR_CAPTURE" || fail "stderr missing start of error response"
grep -q '响应体已截断' "$ERR_CAPTURE" || fail "stderr missing truncation marker"
if grep -q '_TAIL_MARKER_DO_NOT_LEAK' "$ERR_CAPTURE"; then
    fail "stderr leaked content past 500-byte truncation limit"
fi
pass "R2 API error response body is truncated to 500 bytes on stderr"

# 5f: R2 upload proxy mode — full upload order (DMG -> sha256 -> appcast -> latest.json LAST),
# Bearer token kept out of curl argv (0600 header file), proxy takes precedence over legacy CF tokens
MOCK_PROXY="http://127.0.0.1:${MOCK_PORT}/internal/r2"
PROXY_WRAP_DIR="$TMP_DIR/proxy-curl-wrap"
mkdir -p "$PROXY_WRAP_DIR"
CURL_ARGV_LOG="$TMP_DIR/curl-argv.log"
CURL_HEADER_LOG="$TMP_DIR/curl-header.log"
REAL_CURL=$(command -v curl)

cat > "$PROXY_WRAP_DIR/curl" <<'SHIM'
#!/bin/bash
printf '%s\n' "$*" >> "$CURL_ARGV_LOG"
prev=""
for arg in "$@"; do
    if [[ "$prev" == "-H" && "$arg" == @* ]]; then
        hfile="${arg#@}"
        mode=$(stat -f %Lp "$hfile" 2>/dev/null || stat -c %a "$hfile")
        printf 'mode=%s content=%s\n' "$mode" "$(cat "$hfile")" >> "$CURL_HEADER_LOG"
    fi
    prev="$arg"
done
exec "$REAL_CURL" "$@"
SHIM
chmod +x "$PROXY_WRAP_DIR/curl"

: > "$LOG_FILE"
: > "$CURL_ARGV_LOG"
: > "$CURL_HEADER_LOG"
printf 'normal' > "$MOCK_MODE_FILE"
PATH="$PROXY_WRAP_DIR:$PATH" \
REAL_CURL="$REAL_CURL" \
CURL_ARGV_LOG="$CURL_ARGV_LOG" \
CURL_HEADER_LOG="$CURL_HEADER_LOG" \
GITHUB_ACTIONS=true \
MODA_R2_TEST_ALLOW_LOOPBACK_API="1" \
MODA_R2_UPLOAD_PROXY_URL="$MOCK_PROXY" \
MODA_R2_UPLOAD_TOKEN="proxy_secret_tok_999" \
bash "$UPLOAD_SCRIPT" \
    --public-base-url "https://dl.modainnovation.com/" \
    --slug "ModaBar" \
    --tag "v0.17.1" \
    --dmg "$SPECIAL_DMG" \
    --appcast "$SPECIAL_APPCAST" \
    --published-at "$PUBLISHED_AT" >/dev/null

if grep -q 'proxy_secret_tok_999' "$CURL_ARGV_LOG"; then
    fail "MODA_R2_UPLOAD_TOKEN leaked into curl command-line arguments!"
fi
assert_eq "$(wc -l < "$CURL_HEADER_LOG" | tr -d ' ')" "4" "expected 4 header-file curl invocations in proxy mode"
while IFS= read -r hline; do
    assert_eq "$hline" "mode=600 content=Authorization: Bearer proxy_secret_tok_999" "proxy auth header file mode and content"
done < "$CURL_HEADER_LOG"

python3 - "$LOG_FILE" "$SPECIAL_DMG_SHA" <<'PY'
import json, sys

with open(sys.argv[1], encoding="utf-8") as fh:
    reqs = [json.loads(line) for line in fh if line.strip()]
dmg_sha = sys.argv[2]

assert len(reqs) == 4, f"expected 4 PUT requests (no HEAD) in proxy mode, got {len(reqs)}: {reqs}"
expected = [
    ("/internal/r2/modabar/v0.17.1/modaBar%200.17.1%2Btest.dmg", "application/x-apple-diskimage", "public, max-age=31536000, immutable"),
    ("/internal/r2/modabar/v0.17.1/modaBar%200.17.1%2Btest.dmg.sha256", "text/plain; charset=utf-8", "public, max-age=31536000, immutable"),
    ("/internal/r2/modabar/appcast.xml", "application/xml; charset=utf-8", "public, max-age=60, stale-while-revalidate=300"),
    ("/internal/r2/modabar/latest.json", "application/json; charset=utf-8", "public, max-age=60, stale-while-revalidate=300"),
]
for req, (path, ct, cc) in zip(reqs, expected):
    assert req["method"] == "PUT", req
    assert req["path"] == path, (req["path"], path)
    assert "%2F" not in req["path"] and "%2f" not in req["path"], req["path"]
    assert req["authorization"] == "Bearer proxy_secret_tok_999", req["authorization"]
    assert req["content_type"] == ct, (req["content_type"], ct)
    assert req["cache_control"] == cc, (req["cache_control"], cc)
assert reqs[-1]["path"].endswith("/latest.json"), "latest.json must be uploaded last"
assert reqs[0]["body_sha256"] == dmg_sha
assert 'url="https://dl.modainnovation.com/modabar/v0.17.1/modaBar%200.17.1%2Btest.dmg"' in reqs[2]["body"], reqs[2]["body"]
latest = json.loads(reqs[3]["body"])
assert latest["app"] == "modabar" and latest["tag"] == "v0.17.1" and latest["sha256"] == dmg_sha and latest["size"] == 19, latest
PY

# Priority: MODA_R2_UPLOAD_TOKEN takes precedence over CLOUDFLARE_R2_API_TOKEN + CLOUDFLARE_ACCOUNT_ID
: > "$LOG_FILE"
GITHUB_ACTIONS=true \
MODA_R2_TEST_ALLOW_LOOPBACK_API="1" \
MODA_R2_UPLOAD_PROXY_URL="$MOCK_PROXY" \
MODA_R2_UPLOAD_TOKEN="proxy_priority_tok" \
CLOUDFLARE_ACCOUNT_ID="$ACCOUNT_ID" \
CLOUDFLARE_R2_API_TOKEN="legacy_bucket_tok" \
bash "$UPLOAD_SCRIPT" \
    --api-base-url "$MOCK_API" \
    --slug "modabar" \
    --tag "v0.17.1" \
    --dmg "$DMG" >/dev/null
python3 - "$LOG_FILE" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    reqs = [json.loads(line) for line in fh if line.strip()]
assert len(reqs) == 4, reqs
assert all(r["path"].startswith("/internal/r2/") for r in reqs), reqs
assert all(r["authorization"] == "Bearer proxy_priority_tok" for r in reqs), reqs
assert reqs[-1]["path"] == "/internal/r2/modabar/latest.json", reqs[-1]
PY

# HTTPS proxy runtime check (synthetic intercept, no external network): enforces --proto '=https' --proto-redir '=https'
HTTPS_SHIM_DIR="$TMP_DIR/https-proxy-shim"
mkdir -p "$HTTPS_SHIM_DIR"
HTTPS_ARGV_LOG="$TMP_DIR/https-curl-argv.log"
: > "$HTTPS_ARGV_LOG"
cat > "$HTTPS_SHIM_DIR/curl" <<'SHIM'
#!/bin/bash
printf '%s\n' "$*" >> "$HTTPS_ARGV_LOG"
out=""
upload_file=""
url=""
prev=""
for arg in "$@"; do
    case "$prev" in
        -o) out="$arg" ;;
        --upload-file) upload_file="$arg" ;;
        -H)
            if [[ "$arg" == @* ]]; then
                hfile="${arg#@}"
                mode=$(stat -f %Lp "$hfile" 2>/dev/null || stat -c %a "$hfile")
                [[ "$mode" == "600" ]] || exit 91
                grep -qx 'Authorization: Bearer https_proxy_secret' "$hfile" || exit 92
            fi
            ;;
    esac
    prev="$arg"
    url="$arg"
done
size=$(stat -f %z "$upload_file" 2>/dev/null || stat -c %s "$upload_file")
subkey="${url#https://notify.modainnovation.com/internal/r2/}"
printf '{"ok":true,"key":"%s","size":%s,"etag":"https-etag"}\n' "$subkey" "$size" > "$out"
printf '200'
SHIM
chmod +x "$HTTPS_SHIM_DIR/curl"

PATH="$HTTPS_SHIM_DIR:$PATH" \
HTTPS_ARGV_LOG="$HTTPS_ARGV_LOG" \
GITHUB_ACTIONS=true \
MODA_R2_TEST_ALLOW_LOOPBACK_API="" \
MODA_R2_UPLOAD_TOKEN="https_proxy_secret" \
bash "$UPLOAD_SCRIPT" \
    --slug "modabar" \
    --tag "v0.17.1" \
    --dmg "$DMG" >/dev/null
if grep -q 'https_proxy_secret' "$HTTPS_ARGV_LOG"; then
    fail "HTTPS proxy Bearer token leaked into curl command-line arguments!"
fi
assert_eq "$(wc -l < "$HTTPS_ARGV_LOG" | tr -d ' ')" "4" "expected 4 HTTPS proxy curl invocations"
while IFS= read -r cline; do
    grep -Fq -- "--proto =https" <<< "$cline" || fail "missing --proto '=https' in HTTPS proxy curl call: $cline"
    grep -Fq -- "--proto-redir =https" <<< "$cline" || fail "missing --proto-redir '=https' in HTTPS proxy curl call: $cline"
done < "$HTTPS_ARGV_LOG"
pass "R2 proxy upload verifies order (latest.json last), priority, 0600 header file, no argv token leak, and HTTPS-only curl flags"

# 5g: Proxy 4xx (no retry) / 5xx 500-byte error truncation, non-JSON/boolean ok checks, and appcast abort atomicity
for proxy_4xx_case in proxy_fail_401 proxy_fail_403_huge proxy_fail_411 proxy_fail_413; do
    : > "$LOG_FILE"
    printf '%s' "$proxy_4xx_case" > "$MOCK_MODE_FILE"
    PROXY_ERR_CAPTURE="$TMP_DIR/${proxy_4xx_case}.stderr"
    if GITHUB_ACTIONS=true MODA_R2_TEST_ALLOW_LOOPBACK_API="1" \
        MODA_R2_UPLOAD_PROXY_URL="$MOCK_PROXY" MODA_R2_UPLOAD_TOKEN="tok_proxy" \
        bash "$UPLOAD_SCRIPT" --slug "modabar" --tag "v0.17.1" --dmg "$DMG" >/dev/null 2>"$PROXY_ERR_CAPTURE"; then
        fail "expected $proxy_4xx_case to fail"
    fi
    if [[ "$proxy_4xx_case" == "proxy_fail_403_huge" ]]; then
        grep -q 'ERR_403_HEAD_' "$PROXY_ERR_CAPTURE" || fail "403 stderr missing head marker"
        grep -q '响应体已截断' "$PROXY_ERR_CAPTURE" || fail "403 stderr missing truncation marker"
        if grep -q '_403_TAIL_DO_NOT_LEAK' "$PROXY_ERR_CAPTURE"; then
            fail "403 stderr leaked content past 500-byte limit"
        fi
    fi
    python3 - "$LOG_FILE" "$proxy_4xx_case" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    reqs = [json.loads(line) for line in fh if line.strip()]
assert len(reqs) == 1 and reqs[0]["path"].endswith(".dmg"), f"{sys.argv[2]} must not retry and must abort on DMG: {reqs}"
PY
done

: > "$LOG_FILE"
printf 'proxy_fail_500_huge' > "$MOCK_MODE_FILE"
PROXY_ERR_CAPTURE="$TMP_DIR/proxy_fail_500_huge.stderr"
if GITHUB_ACTIONS=true MODA_R2_TEST_ALLOW_LOOPBACK_API="1" \
    MODA_R2_UPLOAD_PROXY_URL="$MOCK_PROXY" MODA_R2_UPLOAD_TOKEN="tok_proxy" \
    bash "$UPLOAD_SCRIPT" --slug "modabar" --tag "v0.17.1" --dmg "$DMG" >/dev/null 2>"$PROXY_ERR_CAPTURE"; then
    fail "expected proxy_fail_500_huge to fail"
fi
grep -q 'ERR_500_HEAD_' "$PROXY_ERR_CAPTURE" || fail "500 stderr missing head marker"
grep -q '响应体已截断' "$PROXY_ERR_CAPTURE" || fail "500 stderr missing truncation marker"
if grep -q '_500_TAIL_DO_NOT_LEAK' "$PROXY_ERR_CAPTURE"; then
    fail "500 stderr leaked content past 500-byte limit"
fi
python3 - "$LOG_FILE" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    reqs = [json.loads(line) for line in fh if line.strip()]
assert reqs and all(r["path"].endswith(".dmg") for r in reqs), f"500 must abort before pointers: {reqs}"
PY

for proxy_bad_resp in proxy_non_json proxy_ok_string proxy_ok_false proxy_bad_size proxy_bad_key; do
    : > "$LOG_FILE"
    printf '%s' "$proxy_bad_resp" > "$MOCK_MODE_FILE"
    if GITHUB_ACTIONS=true MODA_R2_TEST_ALLOW_LOOPBACK_API="1" \
        MODA_R2_UPLOAD_PROXY_URL="$MOCK_PROXY" MODA_R2_UPLOAD_TOKEN="tok_proxy" \
        bash "$UPLOAD_SCRIPT" --slug "modabar" --tag "v0.17.1" --dmg "$DMG" >/dev/null 2>&1; then
        fail "expected $proxy_bad_resp to fail"
    fi
    python3 - "$LOG_FILE" "$proxy_bad_resp" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    reqs = [json.loads(line) for line in fh if line.strip()]
assert len(reqs) == 1 and reqs[0]["path"].endswith(".dmg"), f"{sys.argv[2]} must abort on DMG: {reqs}"
PY
done

# appcast.xml failure must abort cleanly without uploading latest.json
: > "$LOG_FILE"
printf 'proxy_fail_appcast' > "$MOCK_MODE_FILE"
if GITHUB_ACTIONS=true MODA_R2_TEST_ALLOW_LOOPBACK_API="1" \
    MODA_R2_UPLOAD_PROXY_URL="$MOCK_PROXY" MODA_R2_UPLOAD_TOKEN="tok_proxy" \
    bash "$UPLOAD_SCRIPT" --slug "modabar" --tag "v0.17.1" --dmg "$DMG" >/dev/null 2>&1; then
    fail "expected proxy_fail_appcast to fail"
fi
python3 - "$LOG_FILE" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    reqs = [json.loads(line) for line in fh if line.strip()]
paths = [r["path"] for r in reqs]
assert paths == [
    "/internal/r2/modabar/v0.17.1/modaBar-0.17.1-arm64.dmg",
    "/internal/r2/modabar/v0.17.1/modaBar-0.17.1-arm64.dmg.sha256",
    "/internal/r2/modabar/appcast.xml",
], f"appcast failure must abort before latest.json: {paths}"
PY
pass "R2 proxy 4xx (no retry), 5xx 500-byte truncation, non-JSON/boolean ok checks, and appcast abort atomicity pass"

# --- Test 6: no appcast.xml cleanly skips appcast ---
NO_APPCAST_DIR="$TMP_DIR/no-appcast"
mkdir -p "$NO_APPCAST_DIR"
cp "$DMG" "$NO_APPCAST_DIR/modaBar-0.17.1-arm64.dmg"
NO_APPCAST_OUT=$(bash "$UPLOAD_SCRIPT" --slug modabar --tag v0.17.1 --dmg "$NO_APPCAST_DIR/modaBar-0.17.1-arm64.dmg" --dry-run)
if grep -q 'objects/modabar/appcast.xml' <<< "$NO_APPCAST_OUT"; then
    fail "should not plan appcast.xml upload when absent"
fi
ORDER_NO_APPCAST=$(printf '%s\n' "$NO_APPCAST_OUT" | sed -n 's|^\[dry-run\] #[0-9]* PUT .*/objects/\([^ ]*\).*|\1|p' | paste -sd ',' -)
assert_eq "$ORDER_NO_APPCAST" \
    "modabar/v0.17.1/modaBar-0.17.1-arm64.dmg,modabar/v0.17.1/modaBar-0.17.1-arm64.dmg.sha256,modabar/latest.json" \
    "order without appcast"
pass "missing appcast.xml is skipped cleanly"

# --- Test 7: [M1/L3] verify-distribution.sh strict URL allowlist & real Ed25519 verification ---
VERIFY_GH_REPO="$TMP_DIR/verify-gh-repo"
VERIFY_R2_REPO="$TMP_DIR/verify-r2-repo"
VERIFY_CUSTOM_REPO="$TMP_DIR/verify-custom-repo"
VERIFY_WRONG_KEY_REPO="$TMP_DIR/verify-wrong-key-repo"
mkdir -p "$VERIFY_GH_REPO/Resources" "$VERIFY_R2_REPO/Resources" "$VERIFY_CUSTOM_REPO/Resources" "$VERIFY_WRONG_KEY_REPO/Resources" "$TMP_DIR/shims"

write_plist() {
    local dest=$1 feed_url=$2 pub_key=$3
    cat > "$dest" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>modaBar</string>
  <key>CFBundleIdentifier</key><string>com.modainnovation.modabar</string>
  <key>SUFeedURL</key><string>${feed_url}</string>
  <key>SUPublicEDKey</key><string>${pub_key}</string>
</dict>
</plist>
EOF
}

write_plist "$VERIFY_GH_REPO/Resources/Info.plist" "https://github.com/ModaInnovation/modabar/releases/latest/download/appcast.xml" "$PUB_KEY_B64"
write_plist "$VERIFY_R2_REPO/Resources/Info.plist" "https://dl.modainnovation.com/modabar/appcast.xml" "$PUB_KEY_B64"
write_plist "$VERIFY_CUSTOM_REPO/Resources/Info.plist" "https://modainnovation.com/modabar/releases/latest/download/appcast.xml" "$PUB_KEY_B64"
write_plist "$VERIFY_WRONG_KEY_REPO/Resources/Info.plist" "https://dl.modainnovation.com/modabar/appcast.xml" "$ALT_PUB_KEY_B64"

VERIFY_APPCAST_GH="$TMP_DIR/verify-appcast-gh.xml"
VERIFY_APPCAST_R2="$TMP_DIR/verify-appcast-r2.xml"
VERIFY_APPCAST_CUSTOM_UNSIGNED="$TMP_DIR/verify-appcast-custom-unsigned.xml"
VERIFY_APPCAST_CUSTOM="$TMP_DIR/verify-appcast-custom.xml"
VERIFY_APPCAST_NO_BUNDLE_UNSIGNED="$TMP_DIR/verify-appcast-no-bundle-unsigned.xml"
VERIFY_APPCAST_NO_BUNDLE="$TMP_DIR/verify-appcast-no-bundle.xml"
VERIFY_APPCAST_GH_NO_BUNDLE_UNSIGNED="$TMP_DIR/verify-appcast-gh-no-bundle-unsigned.xml"
VERIFY_APPCAST_GH_NO_BUNDLE="$TMP_DIR/verify-appcast-gh-no-bundle.xml"
VERIFY_APPCAST_BAD_URL="$TMP_DIR/verify-appcast-bad-url.xml"
VERIFY_APPCAST_BAD_LEN_UNSIGNED="$TMP_DIR/verify-appcast-bad-len-unsigned.xml"
VERIFY_APPCAST_BAD_LEN="$TMP_DIR/verify-appcast-bad-len.xml"
VERIFY_APPCAST_TAMPERED_FEED="$TMP_DIR/verify-appcast-tampered.xml"
VERIFY_APPCAST_TRAILING="$TMP_DIR/verify-appcast-trailing.xml"
VERIFY_APPCAST_BAD_DMG_SIG_UNSIGNED="$TMP_DIR/verify-appcast-bad-dmg-sig-unsigned.xml"
VERIFY_APPCAST_BAD_DMG_SIG="$TMP_DIR/verify-appcast-bad-dmg-sig.xml"

sign_feed_xml "$PRIV_KEY_FILE" "$APPCAST" "$VERIFY_APPCAST_GH"
cp "$SIGNED_R2_APPCAST" "$VERIFY_APPCAST_R2"
sed 's|https://dl.modainnovation.com/modabar/v0.17.1/modaBar-0.17.1-arm64.dmg|https://modainnovation.com/modabar/releases/download/v0.17.1/modaBar-0.17.1-arm64.dmg|' "$UNSIGNED_R2_APPCAST" > "$VERIFY_APPCAST_CUSTOM_UNSIGNED"
sign_feed_xml "$PRIV_KEY_FILE" "$VERIFY_APPCAST_CUSTOM_UNSIGNED" "$VERIFY_APPCAST_CUSTOM"
grep -v 'bundleIdentifier' "$UNSIGNED_R2_APPCAST" > "$VERIFY_APPCAST_NO_BUNDLE_UNSIGNED"
sign_feed_xml "$PRIV_KEY_FILE" "$VERIFY_APPCAST_NO_BUNDLE_UNSIGNED" "$VERIFY_APPCAST_NO_BUNDLE"
grep -v 'bundleIdentifier' "$APPCAST" > "$VERIFY_APPCAST_GH_NO_BUNDLE_UNSIGNED"
sign_feed_xml "$PRIV_KEY_FILE" "$VERIFY_APPCAST_GH_NO_BUNDLE_UNSIGNED" "$VERIFY_APPCAST_GH_NO_BUNDLE"
[[ "$(sha256_of "$VERIFY_APPCAST_GH")" != "$(sha256_of "$VERIFY_APPCAST_R2")" ]] \
    || fail "test fixture requires distinct GH and R2 appcast digests"

sed 's|https://github.com/ModaInnovation/modabar/releases/download/v0.17.1/modaBar-0.17.1-arm64.dmg|https://evil.example.com/modaBar-0.17.1-arm64.dmg|' "$APPCAST" > "$VERIFY_APPCAST_BAD_URL"
sed "s|length=\"${DMG_SIZE}\"|length=\"999999\"|" "$UNSIGNED_R2_APPCAST" > "$VERIFY_APPCAST_BAD_LEN_UNSIGNED"
sign_feed_xml "$PRIV_KEY_FILE" "$VERIFY_APPCAST_BAD_LEN_UNSIGNED" "$VERIFY_APPCAST_BAD_LEN"
sed 's|<title>modaBar 0.17.1</title>|<title>modaBar 0.17.1 tampered</title>|' "$VERIFY_APPCAST_R2" > "$VERIFY_APPCAST_TAMPERED_FEED"
cp "$VERIFY_APPCAST_R2" "$VERIFY_APPCAST_TRAILING"
printf '<!-- trailing-unsigned -->\n' >> "$VERIFY_APPCAST_TRAILING"
ALT_DMG_SIG=$(sign_file_ed25519 "$ALT_PRIV_KEY_FILE" "$DMG")
sed "s|sparkle:edSignature=\"${DMG_EDSIG}\"|sparkle:edSignature=\"${ALT_DMG_SIG}\"|" "$UNSIGNED_R2_APPCAST" > "$VERIFY_APPCAST_BAD_DMG_SIG_UNSIGNED"
sign_feed_xml "$PRIV_KEY_FILE" "$VERIFY_APPCAST_BAD_DMG_SIG_UNSIGNED" "$VERIFY_APPCAST_BAD_DMG_SIG"

cat > "$TMP_DIR/shims/gh" <<'SHIM'
#!/bin/bash
appcast_sha=$(shasum -a 256 "$MOCK_GH_APPCAST_FILE" | cut -d' ' -f1)
dmg_sha=$(shasum -a 256 "$MOCK_DMG_FILE" | cut -d' ' -f1)
printf '{"assets":[{"name":"appcast.xml","digest":"sha256:%s"},{"name":"modaBar-0.17.1-arm64.dmg","digest":"sha256:%s"}]}\n' "$appcast_sha" "$dmg_sha"
SHIM
chmod +x "$TMP_DIR/shims/gh"

cat > "$TMP_DIR/shims/curl" <<'SHIM'
#!/bin/bash
out=""
url=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        -o) out=$2; shift 2 ;;
        -w|--proto|--proto-redir|--max-time) shift 2 ;;
        -*) shift ;;
        *) url=$1; shift ;;
    esac
done
case "$url" in
    https://github.com/*appcast.xml)
        cp "$MOCK_GH_APPCAST_FILE" "$out"
        printf '%s' "$url"
        ;;
    https://dl.modainnovation.com/*appcast.xml|https://modainnovation.com/*appcast.xml)
        cp "$MOCK_R2_APPCAST_FILE" "$out"
        printf '%s' "$url"
        ;;
    https://modainnovation.com/modabar/download*)
        cp "$MOCK_DMG_FILE" "$out"
        printf '%s' "$MOCK_REDIRECT_TARGET"
        ;;
    *)
        cp "$MOCK_DMG_FILE" "$out"
        printf '%s' "$url"
        ;;
esac
SHIM
chmod +x "$TMP_DIR/shims/curl"

run_verify() {
    local repo_dir=$1 gh_appcast=$2 r2_appcast=$3 redirect_target=$4 extra_urls=${5:-https://modainnovation.com/modabar/download}
    (
        cd "$repo_dir" || exit 1
        PATH="$TMP_DIR/shims:$PATH" \
        GITHUB_REPOSITORY="ModaInnovation/modabar" \
        GH_REPO="ModaInnovation/modabar" \
        MOCK_GH_APPCAST_FILE="$gh_appcast" \
        MOCK_R2_APPCAST_FILE="$r2_appcast" \
        MOCK_DMG_FILE="$DMG" \
        MOCK_REDIRECT_TARGET="$redirect_target" \
        MODA_EXTRA_DOWNLOAD_URLS="$extra_urls" \
        bash "$VERIFY_SCRIPT" v0.17.1
    )
}

run_verify "$VERIFY_GH_REPO" "$VERIFY_APPCAST_GH" "$VERIFY_APPCAST_R2" \
    "https://release-assets.githubusercontent.com/github-production-release-asset/123/modaBar-0.17.1-arm64.dmg" >/dev/null
pass "verify-distribution accepts signed GitHub appcast + GitHub Releases redirect + valid DMG Ed25519 signature"

run_verify "$VERIFY_GH_REPO" "$VERIFY_APPCAST_GH" "$VERIFY_APPCAST_R2" \
    "https://dl.modainnovation.com/modabar/v0.17.1/modaBar-0.17.1-arm64.dmg" >/dev/null
pass "verify-distribution accepts signed GitHub appcast + R2 redirect"

run_verify "$VERIFY_R2_REPO" "$VERIFY_APPCAST_GH" "$VERIFY_APPCAST_R2" \
    "https://dl.modainnovation.com/modabar/v0.17.1/modaBar-0.17.1-arm64.dmg" >/dev/null
pass "verify-distribution accepts R2 SUFeedURL with real Ed25519 feed + DMG signature verification"

run_verify "$VERIFY_CUSTOM_REPO" "$VERIFY_APPCAST_GH" "$VERIFY_APPCAST_CUSTOM" \
    "https://dl.modainnovation.com/modabar/v0.17.1/modaBar-0.17.1-arm64.dmg" >/dev/null
pass "verify-distribution accepts modainnovation.com fallback enclosure URL with Ed25519 verification"

# Negative Ed25519 & bundleIdentifier cases (all must fail immediately)
if run_verify "$VERIFY_GH_REPO" "$APPCAST" "$VERIFY_APPCAST_R2" \
    "https://dl.modainnovation.com/modabar/v0.17.1/modaBar-0.17.1-arm64.dmg" >/dev/null 2>&1; then
    fail "verify-distribution should reject unsigned GitHub appcast.xml"
fi
if run_verify "$VERIFY_GH_REPO" "$VERIFY_APPCAST_GH_NO_BUNDLE" "$VERIFY_APPCAST_R2" \
    "https://dl.modainnovation.com/modabar/v0.17.1/modaBar-0.17.1-arm64.dmg" >/dev/null 2>&1; then
    fail "verify-distribution should reject GitHub appcast.xml missing bundleIdentifier"
fi
if run_verify "$VERIFY_R2_REPO" "$VERIFY_APPCAST_GH" "$VERIFY_APPCAST_NO_BUNDLE" \
    "https://dl.modainnovation.com/modabar/v0.17.1/modaBar-0.17.1-arm64.dmg" >/dev/null 2>&1; then
    fail "verify-distribution should reject R2 appcast.xml missing bundleIdentifier"
fi
if run_verify "$VERIFY_R2_REPO" "$VERIFY_APPCAST_GH" "$UNSIGNED_R2_APPCAST" \
    "https://dl.modainnovation.com/modabar/v0.17.1/modaBar-0.17.1-arm64.dmg" >/dev/null 2>&1; then
    fail "verify-distribution should reject unsigned R2 appcast.xml"
fi
if run_verify "$VERIFY_R2_REPO" "$VERIFY_APPCAST_GH" "$VERIFY_APPCAST_TAMPERED_FEED" \
    "https://dl.modainnovation.com/modabar/v0.17.1/modaBar-0.17.1-arm64.dmg" >/dev/null 2>&1; then
    fail "verify-distribution should reject tampered R2 appcast.xml"
fi
if run_verify "$VERIFY_R2_REPO" "$VERIFY_APPCAST_GH" "$VERIFY_APPCAST_TRAILING" \
    "https://dl.modainnovation.com/modabar/v0.17.1/modaBar-0.17.1-arm64.dmg" >/dev/null 2>&1; then
    fail "verify-distribution should reject R2 appcast.xml with trailing unsigned content"
fi
if run_verify "$VERIFY_WRONG_KEY_REPO" "$VERIFY_APPCAST_GH" "$VERIFY_APPCAST_R2" \
    "https://dl.modainnovation.com/modabar/v0.17.1/modaBar-0.17.1-arm64.dmg" >/dev/null 2>&1; then
    fail "verify-distribution should reject R2 appcast.xml signed by wrong Ed25519 key"
fi
if run_verify "$VERIFY_R2_REPO" "$VERIFY_APPCAST_GH" "$VERIFY_APPCAST_BAD_DMG_SIG" \
    "https://dl.modainnovation.com/modabar/v0.17.1/modaBar-0.17.1-arm64.dmg" >/dev/null 2>&1; then
    fail "verify-distribution should reject DMG with invalid sparkle:edSignature"
fi
pass "verify-distribution rejects unsigned, tampered, trailing-appended, wrong-key feeds and invalid DMG Ed25519 signatures"

if run_verify "$VERIFY_R2_REPO" "$VERIFY_APPCAST_GH" "$VERIFY_APPCAST_BAD_LEN" \
    "https://dl.modainnovation.com/modabar/v0.17.1/modaBar-0.17.1-arm64.dmg" >/dev/null 2>&1; then
    fail "verify-distribution should reject R2 appcast with mismatched enclosure length"
fi
pass "verify-distribution rejects R2 appcast with mismatched enclosure length"

# Globbing safety: '?' in query URL must not expand against local files
touch "$VERIFY_R2_REPO/https:"
run_verify "$VERIFY_R2_REPO" "$VERIFY_APPCAST_GH" "$VERIFY_APPCAST_R2" \
    "https://dl.modainnovation.com/modabar/v0.17.1/modaBar-0.17.1-arm64.dmg" \
    "https://modainnovation.com/modabar/download?v=1" >/dev/null
pass "verify-distribution handles query URLs without pathname glob expansion"

for bad_target in \
    "https://evil.example.com/modaBar-0.17.1-arm64.dmg" \
    "https://dl.modainnovation.com.evil.com/modabar/v0.17.1/modaBar-0.17.1-arm64.dmg" \
    "https://dl.modainnovation.com:443@evil.com/modabar/v0.17.1/modaBar-0.17.1-arm64.dmg" \
    "http://dl.modainnovation.com/modabar/v0.17.1/modaBar-0.17.1-arm64.dmg" \
    "https://.githubusercontent.com/modabar/v0.17.1/modaBar-0.17.1-arm64.dmg" \
    "https://raw.githubusercontent.com/modabar/v0.17.1/modaBar-0.17.1-arm64.dmg"; do
    if run_verify "$VERIFY_GH_REPO" "$VERIFY_APPCAST_GH" "$VERIFY_APPCAST_R2" "$bad_target" >/dev/null 2>&1; then
        fail "verify-distribution should reject redirect target: $bad_target"
    fi
done
pass "verify-distribution rejects spoofed, userinfo, non-HTTPS, empty-label, and raw.githubusercontent.com redirects"

if run_verify "$VERIFY_GH_REPO" "$VERIFY_APPCAST_BAD_URL" "$VERIFY_APPCAST_R2" \
    "https://dl.modainnovation.com/modabar/v0.17.1/modaBar-0.17.1-arm64.dmg" >/dev/null 2>&1; then
    fail "verify-distribution should reject unexpected appcast enclosure URL"
fi
pass "verify-distribution rejects unexpected appcast enclosure URL"

echo "ALL TESTS PASSED"
