#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
LIB_SCRIPT="$ROOT_DIR/scripts/macos/lib.sh"
VERIFY_SCRIPT="$ROOT_DIR/scripts/macos/verify-distribution.sh"

TMP_DIR=$(mktemp -d)
cleanup() {
    rm -rf -- "$TMP_DIR"
}
trap cleanup EXIT

pass() { printf 'PASS: %s\n' "$1"; }
fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }

# --- 1. Static workflow & script hardening invariants ---
bash "$ROOT_DIR/tests/test-hardening.sh" --static-only

# Build a restricted PATH hiding macOS-only tools (plutil, xmllint, swift) so tests exercise
# the exact Linux (plistlib + ElementTree + OpenSSL 3+ Ed25519) code path whenever available.
NO_APPLE_BIN="$TMP_DIR/no-apple-bin"
mkdir -p "$NO_APPLE_BIN"
for tool in bash sh python3 openssl cat tr grep awk sed cut mktemp cp rm mkdir dirname basename chmod stat git curl tail head env id find jq; do
    if tool_path=$(command -v "$tool" 2>/dev/null); then
        ln -sf "$tool_path" "$NO_APPLE_BIN/$tool"
    fi
done
if sha_path=$(command -v sha256sum 2>/dev/null); then
    ln -sf "$sha_path" "$NO_APPLE_BIN/sha256sum"
elif shasum_path=$(command -v shasum 2>/dev/null); then
    ln -sf "$shasum_path" "$NO_APPLE_BIN/shasum"
fi

# Verify plutil is actually hidden in NO_APPLE_BIN
if PATH="$NO_APPLE_BIN" command -v plutil >/dev/null 2>&1; then
    fail "expected plutil to be hidden in restricted PATH"
fi

# --- 2. lib.sh moda_plist_get & moda_load_config via Python plistlib fallback ---
write_plist() {
    local dest=$1 app_name=$2 bundle_id=$3 feed_url=${4:-} pub_key=${5:-} extra_xml=${6:-}
    cat > "$dest" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>${app_name}</string>
  <key>CFBundleIdentifier</key><string>${bundle_id}</string>
  ${feed_url:+<key>SUFeedURL</key><string>${feed_url}</string>}
  ${pub_key:+<key>SUPublicEDKey</key><string>${pub_key}</string>}
  <key>SURequireSignedFeed</key><true/>
  ${extra_xml}
</dict>
</plist>
EOF
}

LIB_REPO="$TMP_DIR/lib-repo"
mkdir -p "$LIB_REPO/Resources"
write_plist "$LIB_REPO/Resources/Info.plist" "modaBar" "com.modainnovation.modabar" "" "" "<key>DisabledFlag</key><false/>"
(
    cd "$LIB_REPO" || exit 1
    PATH="$NO_APPLE_BIN"
    # shellcheck source=lib.sh
    source "$LIB_SCRIPT"
    moda_load_config
    [[ "$MODA_APP_NAME" == "modaBar" ]]
    [[ "$MODA_EXECUTABLE_NAME" == "modaBar" ]]
    [[ "$MODA_BUNDLE_ID" == "com.modainnovation.modabar" ]]
    [[ "$(moda_plist_get SURequireSignedFeed "$MODA_INFO_PLIST")" == "true" ]]
    [[ "$(moda_plist_get DisabledFlag "$MODA_INFO_PLIST")" == "false" ]]
) || fail "lib.sh plistlib fallback failed on valid plist"

write_plist "$LIB_REPO/Resources/Info.plist" "bad..name" "com.modainnovation.modabar"
if (
    cd "$LIB_REPO" || exit 1
    PATH="$NO_APPLE_BIN"
    # shellcheck source=lib.sh
    source "$LIB_SCRIPT"
    moda_load_config
) >/dev/null 2>&1; then
    fail "lib.sh plistlib fallback accepted '..' in CFBundleName"
fi
write_plist "$LIB_REPO/Resources/Info.plist" "modaBar" "com.bad..id"
if (
    cd "$LIB_REPO" || exit 1
    PATH="$NO_APPLE_BIN"
    # shellcheck source=lib.sh
    source "$LIB_SCRIPT"
    moda_load_config
) >/dev/null 2>&1; then
    fail "lib.sh plistlib fallback accepted invalid CFBundleIdentifier"
fi
# Binary plist format check
python3 - "$LIB_REPO/Resources/Info.plist" <<'PY'
import plistlib, sys
data = {
    "CFBundleName": "modaBinary",
    "CFBundleIdentifier": "com.modainnovation.modabinary",
    "SURequireSignedFeed": True,
    "DisabledFlag": False,
}
with open(sys.argv[1], "wb") as fh:
    plistlib.dump(data, fh, fmt=plistlib.FMT_BINARY)
PY
(
    cd "$LIB_REPO" || exit 1
    PATH="$NO_APPLE_BIN"
    # shellcheck source=lib.sh
    source "$LIB_SCRIPT"
    moda_load_config
    [[ "$MODA_APP_NAME" == "modaBinary" ]]
    [[ "$MODA_BUNDLE_ID" == "com.modainnovation.modabinary" ]]
    [[ "$(moda_plist_get SURequireSignedFeed "$MODA_INFO_PLIST")" == "true" ]]
    [[ "$(moda_plist_get DisabledFlag "$MODA_INFO_PLIST")" == "false" ]]
) || fail "lib.sh plistlib fallback failed on binary plist"
pass "lib.sh moda_plist_get and moda_load_config work via Python plistlib without plutil (XML and binary)"

# --- 3. verify-distribution.sh cross-platform XML + DOCTYPE/ENTITY rejection + Ed25519 ---
USE_OPENSSL_ED25519=false
OSSL_HELP=$(PATH="$NO_APPLE_BIN" openssl pkeyutl -help 2>&1 || true)
if [[ "$OSSL_HELP" == *"-rawin"* ]]; then
    USE_OPENSSL_ED25519=true
fi

VERIFY_PATH="$NO_APPLE_BIN"
if [[ "$USE_OPENSSL_ED25519" == false ]]; then
    if ! command -v swift >/dev/null 2>&1; then
        fail "neither OpenSSL -rawin nor swift is available for Ed25519 tests"
    fi
    VERIFY_PATH="$NO_APPLE_BIN:$(dirname "$(command -v swift)")"
fi

KEY_DIR="$TMP_DIR/keys"
mkdir -p "$KEY_DIR"
PRIV_KEY="$KEY_DIR/priv.pem"
ALT_PRIV_KEY="$KEY_DIR/alt.pem"

if [[ "$USE_OPENSSL_ED25519" == true ]]; then
    PATH="$NO_APPLE_BIN" openssl genpkey -algorithm ED25519 -out "$PRIV_KEY" >/dev/null 2>&1
    PATH="$NO_APPLE_BIN" openssl genpkey -algorithm ED25519 -out "$ALT_PRIV_KEY" >/dev/null 2>&1
    PUB_KEY_B64=$(PATH="$NO_APPLE_BIN" openssl pkey -in "$PRIV_KEY" -pubout -outform DER | tail -c 32 | python3 -c 'import base64,sys; print(base64.b64encode(sys.stdin.buffer.read()).decode("ascii"), end="")')
    ALT_PUB_KEY_B64=$(PATH="$NO_APPLE_BIN" openssl pkey -in "$ALT_PRIV_KEY" -pubout -outform DER | tail -c 32 | python3 -c 'import base64,sys; print(base64.b64encode(sys.stdin.buffer.read()).decode("ascii"), end="")')
else
    PUB_KEY_B64=$(swift -e 'import Foundation; import CryptoKit
let k = Curve25519.Signing.PrivateKey()
try k.rawRepresentation.base64EncodedData().write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
print(k.publicKey.rawRepresentation.base64EncodedString(), terminator: "")' "$PRIV_KEY")
    ALT_PUB_KEY_B64=$(swift -e 'import Foundation; import CryptoKit
let k = Curve25519.Signing.PrivateKey()
try k.rawRepresentation.base64EncodedData().write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
print(k.publicKey.rawRepresentation.base64EncodedString(), terminator: "")' "$ALT_PRIV_KEY")
fi

sign_file_b64() {
    local key_file=$1 data_file=$2
    if [[ "$USE_OPENSSL_ED25519" == true ]]; then
        local sig_bin="$TMP_DIR/tmp.sig"
        PATH="$NO_APPLE_BIN" openssl pkeyutl -sign -rawin -inkey "$key_file" -in "$data_file" -out "$sig_bin" >/dev/null 2>&1
        python3 -c 'import base64,sys; print(base64.b64encode(open(sys.argv[1],"rb").read()).decode("ascii"), end="")' "$sig_bin"
        rm -f -- "$sig_bin"
    else
        swift -e 'import Foundation; import CryptoKit
let seed = Data(base64Encoded: try String(contentsOfFile: CommandLine.arguments[1], encoding: .utf8))!
let k = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
let d = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2]))
print(try k.signature(for: d).base64EncodedString(), terminator: "")' "$key_file" "$data_file"
    fi
}

sign_feed_xml() {
    local key_file=$1 src_xml=$2 dst_xml=$3 sig_b64 len
    sig_b64=$(sign_file_b64 "$key_file" "$src_xml")
    len=$(python3 -c 'import os,sys; print(os.path.getsize(sys.argv[1]))' "$src_xml")
    cat "$src_xml" > "$dst_xml"
    printf '<!-- sparkle-signatures:\nedSignature: %s\nlength: %s\n-->\n' "$sig_b64" "$len" >> "$dst_xml"
}

DMG="$TMP_DIR/modaBar-0.17.1-arm64.dmg"
printf 'linux-verify-test-dmg-bytes' > "$DMG"
DMG_SIZE=$(python3 -c 'import os,sys; print(os.path.getsize(sys.argv[1]))' "$DMG")
DMG_SIG=$(sign_file_b64 "$PRIV_KEY" "$DMG")
ALT_DMG_SIG=$(sign_file_b64 "$ALT_PRIV_KEY" "$DMG")

GH_UNSIGNED="$TMP_DIR/gh-unsigned.xml"
R2_UNSIGNED="$TMP_DIR/r2-unsigned.xml"
cat > "$GH_UNSIGNED" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>modaBar</title>
    <sparkle:bundleIdentifier>com.modainnovation.modabar</sparkle:bundleIdentifier>
    <item>
      <title>modaBar 0.17.1</title>
      <sparkle:version>10</sparkle:version>
      <sparkle:shortVersionString>0.17.1</sparkle:shortVersionString>
      <enclosure url="https://github.com/ModaInnovation/modabar/releases/download/v0.17.1/modaBar-0.17.1-arm64.dmg" length="${DMG_SIZE}" type="application/octet-stream" sparkle:edSignature="${DMG_SIG}"/>
    </item>
  </channel>
</rss>
EOF
sed 's|https://github.com/ModaInnovation/modabar/releases/download/v0.17.1/modaBar-0.17.1-arm64.dmg|https://dl.modainnovation.com/modabar/v0.17.1/modaBar-0.17.1-arm64.dmg|' "$GH_UNSIGNED" > "$R2_UNSIGNED"

GH_SIGNED="$TMP_DIR/gh-signed.xml"
R2_SIGNED="$TMP_DIR/r2-signed.xml"
sign_feed_xml "$PRIV_KEY" "$GH_UNSIGNED" "$GH_SIGNED"
sign_feed_xml "$PRIV_KEY" "$R2_UNSIGNED" "$R2_SIGNED"

GH_DESC_UNSIGNED="$TMP_DIR/gh-desc-unsigned.xml"
R2_DESC_UNSIGNED="$TMP_DIR/r2-desc-unsigned.xml"
GH_DESC_SIGNED="$TMP_DIR/gh-desc-signed.xml"
R2_DESC_SIGNED="$TMP_DIR/r2-desc-signed.xml"
DESC_CDATA="<description><![CDATA[<h3>What's New</h3><ul><li>Fix &lt;script&gt; &amp; &lt;!DOCTYPE&gt; 中文更新</li></ul>]]]]><![CDATA[><p>ok</p>]]></description>"
python3 - "$GH_UNSIGNED" "$GH_DESC_UNSIGNED" "$DESC_CDATA" <<'PY'
import sys
src, dst, desc = sys.argv[1:4]
raw = open(src, encoding="utf-8").read()
open(dst, "w", encoding="utf-8").write(raw.replace("      <enclosure ", f"      {desc}\n      <enclosure ", 1))
PY
python3 - "$R2_UNSIGNED" "$R2_DESC_UNSIGNED" "$DESC_CDATA" <<'PY'
import sys
src, dst, desc = sys.argv[1:4]
raw = open(src, encoding="utf-8").read()
open(dst, "w", encoding="utf-8").write(raw.replace("      <enclosure ", f"      {desc}\n      <enclosure ", 1))
PY
sign_feed_xml "$PRIV_KEY" "$GH_DESC_UNSIGNED" "$GH_DESC_SIGNED"
sign_feed_xml "$PRIV_KEY" "$R2_DESC_UNSIGNED" "$R2_DESC_SIGNED"

NO_BUNDLE_UNSIGNED="$TMP_DIR/no-bundle-unsigned.xml"
NO_BUNDLE_SIGNED="$TMP_DIR/no-bundle-signed.xml"
grep -v 'bundleIdentifier' "$R2_UNSIGNED" > "$NO_BUNDLE_UNSIGNED"
sign_feed_xml "$PRIV_KEY" "$NO_BUNDLE_UNSIGNED" "$NO_BUNDLE_SIGNED"

TAMPERED="$TMP_DIR/tampered.xml"
sed 's|<title>modaBar 0.17.1</title>|<title>tampered</title>|' "$R2_SIGNED" > "$TAMPERED"

TRAILING="$TMP_DIR/trailing.xml"
cp "$R2_SIGNED" "$TRAILING"
printf '<!-- trailing -->\n' >> "$TRAILING"

BAD_DMG_SIG_UNSIGNED="$TMP_DIR/bad-dmg-sig-unsigned.xml"
BAD_DMG_SIG_SIGNED="$TMP_DIR/bad-dmg-sig-signed.xml"
sed "s|sparkle:edSignature=\"${DMG_SIG}\"|sparkle:edSignature=\"${ALT_DMG_SIG}\"|" "$R2_UNSIGNED" > "$BAD_DMG_SIG_UNSIGNED"
sign_feed_xml "$PRIV_KEY" "$BAD_DMG_SIG_UNSIGNED" "$BAD_DMG_SIG_SIGNED"

DOCTYPE_UNSIGNED="$TMP_DIR/doctype-unsigned.xml"
DOCTYPE_SIGNED="$TMP_DIR/doctype-signed.xml"
python3 - "$R2_UNSIGNED" "$DOCTYPE_UNSIGNED" <<'PY'
import sys
raw = open(sys.argv[1], encoding="utf-8").read()
raw = raw.replace("<rss ", "<!DOCTYPE rss [<!ELEMENT rss ANY>]>\n<rss ", 1)
open(sys.argv[2], "w", encoding="utf-8").write(raw)
PY
sign_feed_xml "$PRIV_KEY" "$DOCTYPE_UNSIGNED" "$DOCTYPE_SIGNED"

DOCTYPE_LOWER_UNSIGNED="$TMP_DIR/doctype-lower-unsigned.xml"
DOCTYPE_LOWER_SIGNED="$TMP_DIR/doctype-lower-signed.xml"
python3 - "$R2_UNSIGNED" "$DOCTYPE_LOWER_UNSIGNED" <<'PY'
import sys
raw = open(sys.argv[1], encoding="utf-8").read()
raw = raw.replace("<rss ", "<!doctype rss [<!element rss ANY>]>\n<rss ", 1)
open(sys.argv[2], "w", encoding="utf-8").write(raw)
PY
sign_feed_xml "$PRIV_KEY" "$DOCTYPE_LOWER_UNSIGNED" "$DOCTYPE_LOWER_SIGNED"

ENTITY_UNSIGNED="$TMP_DIR/entity-unsigned.xml"
ENTITY_SIGNED="$TMP_DIR/entity-signed.xml"
python3 - "$R2_UNSIGNED" "$ENTITY_UNSIGNED" <<'PY'
import sys
raw = open(sys.argv[1], encoding="utf-8").read()
raw = raw.replace("<rss ", '<!ENTITY xxe "boom">\n<rss ', 1)
open(sys.argv[2], "w", encoding="utf-8").write(raw)
PY
sign_feed_xml "$PRIV_KEY" "$ENTITY_UNSIGNED" "$ENTITY_SIGNED"

ENTITY_LOWER_UNSIGNED="$TMP_DIR/entity-lower-unsigned.xml"
ENTITY_LOWER_SIGNED="$TMP_DIR/entity-lower-signed.xml"
python3 - "$R2_UNSIGNED" "$ENTITY_LOWER_UNSIGNED" <<'PY'
import sys
raw = open(sys.argv[1], encoding="utf-8").read()
raw = raw.replace("<rss ", '<!entity xxe "boom">\n<rss ', 1)
open(sys.argv[2], "w", encoding="utf-8").write(raw)
PY
sign_feed_xml "$PRIV_KEY" "$ENTITY_LOWER_UNSIGNED" "$ENTITY_LOWER_SIGNED"

SHIMS="$TMP_DIR/shims"
mkdir -p "$SHIMS"
cat > "$SHIMS/gh" <<'SHIM'
#!/bin/bash
appcast_sha=$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$MOCK_GH_APPCAST_FILE")
dmg_sha=$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$MOCK_DMG_FILE")
printf '{"assets":[{"name":"appcast.xml","digest":"sha256:%s"},{"name":"modaBar-0.17.1-arm64.dmg","digest":"sha256:%s"}]}\n' "$appcast_sha" "$dmg_sha"
SHIM
cat > "$SHIMS/curl" <<'SHIM'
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
chmod +x "$SHIMS/gh" "$SHIMS/curl"

GH_REPO_DIR="$TMP_DIR/gh-repo"
R2_REPO_DIR="$TMP_DIR/r2-repo"
WRONG_REPO_DIR="$TMP_DIR/wrong-repo"
SHORT_KEY_REPO_DIR="$TMP_DIR/short-key-repo"
mkdir -p "$GH_REPO_DIR/Resources" "$R2_REPO_DIR/Resources" "$WRONG_REPO_DIR/Resources" "$SHORT_KEY_REPO_DIR/Resources"
write_plist "$GH_REPO_DIR/Resources/Info.plist" "modaBar" "com.modainnovation.modabar" \
    "https://github.com/ModaInnovation/modabar/releases/latest/download/appcast.xml" "$PUB_KEY_B64"
write_plist "$R2_REPO_DIR/Resources/Info.plist" "modaBar" "com.modainnovation.modabar" \
    "https://dl.modainnovation.com/modabar/appcast.xml" "$PUB_KEY_B64"
write_plist "$WRONG_REPO_DIR/Resources/Info.plist" "modaBar" "com.modainnovation.modabar" \
    "https://dl.modainnovation.com/modabar/appcast.xml" "$ALT_PUB_KEY_B64"
write_plist "$SHORT_KEY_REPO_DIR/Resources/Info.plist" "modaBar" "com.modainnovation.modabar" \
    "https://dl.modainnovation.com/modabar/appcast.xml" "MTIzNDU2Nzg5MDEyMzQ1Ng=="

run_verify() {
    local repo_dir=$1 gh_xml=$2 r2_xml=$3 redir=$4
    (
        cd "$repo_dir" || exit 1
        PATH="$SHIMS:$VERIFY_PATH" \
        GITHUB_REPOSITORY="ModaInnovation/modabar" \
        GH_REPO="ModaInnovation/modabar" \
        MOCK_GH_APPCAST_FILE="$gh_xml" \
        MOCK_R2_APPCAST_FILE="$r2_xml" \
        MOCK_DMG_FILE="$DMG" \
        MOCK_REDIRECT_TARGET="$redir" \
        MODA_EXTRA_DOWNLOAD_URLS="https://modainnovation.com/modabar/download" \
        bash "$VERIFY_SCRIPT" v0.17.1
    )
}

run_verify "$GH_REPO_DIR" "$GH_SIGNED" "$R2_SIGNED" "https://dl.modainnovation.com/modabar/v0.17.1/modaBar-0.17.1-arm64.dmg" >/dev/null
run_verify "$R2_REPO_DIR" "$GH_SIGNED" "$R2_SIGNED" "https://dl.modainnovation.com/modabar/v0.17.1/modaBar-0.17.1-arm64.dmg" >/dev/null
run_verify "$GH_REPO_DIR" "$GH_DESC_SIGNED" "$R2_DESC_SIGNED" "https://dl.modainnovation.com/modabar/v0.17.1/modaBar-0.17.1-arm64.dmg" >/dev/null
run_verify "$R2_REPO_DIR" "$GH_DESC_SIGNED" "$R2_DESC_SIGNED" "https://dl.modainnovation.com/modabar/v0.17.1/modaBar-0.17.1-arm64.dmg" >/dev/null
pass "verify-distribution.sh passes GitHub and R2 verification (incl. CDATA <description>) without plutil/xmllint (openssl_ed25519=${USE_OPENSSL_ED25519})"

for case_spec in \
    "doctype:$R2_REPO_DIR:$GH_SIGNED:$DOCTYPE_SIGNED:https://dl.modainnovation.com/modabar/v0.17.1/modaBar-0.17.1-arm64.dmg" \
    "doctype-lower:$R2_REPO_DIR:$GH_SIGNED:$DOCTYPE_LOWER_SIGNED:https://dl.modainnovation.com/modabar/v0.17.1/modaBar-0.17.1-arm64.dmg" \
    "entity:$R2_REPO_DIR:$GH_SIGNED:$ENTITY_SIGNED:https://dl.modainnovation.com/modabar/v0.17.1/modaBar-0.17.1-arm64.dmg" \
    "entity-lower:$R2_REPO_DIR:$GH_SIGNED:$ENTITY_LOWER_SIGNED:https://dl.modainnovation.com/modabar/v0.17.1/modaBar-0.17.1-arm64.dmg" \
    "unsigned:$R2_REPO_DIR:$GH_SIGNED:$R2_UNSIGNED:https://dl.modainnovation.com/modabar/v0.17.1/modaBar-0.17.1-arm64.dmg" \
    "tampered:$R2_REPO_DIR:$GH_SIGNED:$TAMPERED:https://dl.modainnovation.com/modabar/v0.17.1/modaBar-0.17.1-arm64.dmg" \
    "trailing:$R2_REPO_DIR:$GH_SIGNED:$TRAILING:https://dl.modainnovation.com/modabar/v0.17.1/modaBar-0.17.1-arm64.dmg" \
    "wrong-key:$WRONG_REPO_DIR:$GH_SIGNED:$R2_SIGNED:https://dl.modainnovation.com/modabar/v0.17.1/modaBar-0.17.1-arm64.dmg" \
    "short-key:$SHORT_KEY_REPO_DIR:$GH_SIGNED:$R2_SIGNED:https://dl.modainnovation.com/modabar/v0.17.1/modaBar-0.17.1-arm64.dmg" \
    "bad-dmg-sig:$R2_REPO_DIR:$GH_SIGNED:$BAD_DMG_SIG_SIGNED:https://dl.modainnovation.com/modabar/v0.17.1/modaBar-0.17.1-arm64.dmg" \
    "no-bundle:$R2_REPO_DIR:$GH_SIGNED:$NO_BUNDLE_SIGNED:https://dl.modainnovation.com/modabar/v0.17.1/modaBar-0.17.1-arm64.dmg" \
    "spoofed-redir:$R2_REPO_DIR:$GH_SIGNED:$R2_SIGNED:https://evil.example.com/modaBar-0.17.1-arm64.dmg"; do
    label=${case_spec%%:*}
    rest=${case_spec#*:}
    repo_dir=${rest%%:*}
    rest=${rest#*:}
    gh_xml=${rest%%:*}
    rest=${rest#*:}
    r2_xml=${rest%%:*}
    redir=${rest#*:}
    if run_verify "$repo_dir" "$gh_xml" "$r2_xml" "$redir" >/dev/null 2>&1; then
        fail "verify-distribution.sh accepted negative case: $label"
    fi
done
pass "verify-distribution.sh rejects DOCTYPE, ENTITY, unsigned/tampered/trailing/wrong-key feeds, invalid DMG sig, missing bundleId, and spoofed redirect"

echo "ALL LINUX CROSS-PLATFORM TESTS PASSED"
