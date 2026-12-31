#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
UNPACK_SCRIPT="$ROOT_DIR/scripts/macos/unpack-unsigned-app.sh"
SIGN_SCRIPT="$ROOT_DIR/scripts/macos/sign-and-package.sh"

TMP_DIR=$(mktemp -d)
TEMP_KEYCHAINS=()
ORIG_KEYCHAINS=()
KEYCHAINS_MODIFIED=false
cleanup() {
    if [[ "$KEYCHAINS_MODIFIED" == true && ${#ORIG_KEYCHAINS[@]} -gt 0 ]]; then
        security list-keychains -d user -s "${ORIG_KEYCHAINS[@]}" >/dev/null 2>&1 || true
    fi
    for kc in ${TEMP_KEYCHAINS[@]+"${TEMP_KEYCHAINS[@]}"}; do
        security delete-keychain "$kc" >/dev/null 2>&1 || true
    done
    rm -rf -- "$TMP_DIR"
}
trap cleanup EXIT

pass() { printf 'PASS: %s\n' "$1"; }
fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }

write_host_plist() {
    local dest=$1
    local ver=${2:-2.4.0}
    local build=${3:-42}
    cat > "$dest" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>DemoApp</string>
  <key>CFBundleExecutable</key><string>DemoApp</string>
  <key>CFBundleIdentifier</key><string>com.modainnovation.demoapp</string>
  <key>CFBundleShortVersionString</key><string>${ver}</string>
  <key>CFBundleVersion</key><string>${build}</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
</dict></plist>
EOF
}

write_appex_plist() {
    local dest=$1
    local bundle_id=${2:-com.modainnovation.demoapp.quicklook}
    local ext_point=${3:-com.apple.quicklook.preview}
    local pkg_type=${4:-XPC!}
    local exec_name=${5:-TestQuickLook}
    local ver=${6:-0.1.0}
    local build=${7:-1}
    cat > "$dest" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>TestQuickLook</string>
  <key>CFBundleExecutable</key><string>${exec_name}</string>
  <key>CFBundleIdentifier</key><string>${bundle_id}</string>
  <key>CFBundlePackageType</key><string>${pkg_type}</string>
  <key>CFBundleShortVersionString</key><string>${ver}</string>
  <key>CFBundleVersion</key><string>${build}</string>
  <key>NSExtension</key><dict>
    <key>NSExtensionPointIdentifier</key><string>${ext_point}</string>
    <key>NSExtensionPrincipalClass</key><string>PreviewViewController</string>
  </dict>
</dict></plist>
EOF
}

make_cert_and_keychain() {
    local prefix=$1
    local cn=$2
    local kc_path=$3
    local kc_pass=$4
    /usr/bin/openssl req -new -x509 -newkey rsa:2048 -nodes -sha256 -days 1 -subj "/CN=${cn}" \
        -addext 'basicConstraints=critical,CA:FALSE' \
        -addext 'keyUsage=critical,digitalSignature' \
        -addext 'extendedKeyUsage=critical,codeSigning' \
        -keyout "${prefix}.key" -out "${prefix}.crt" 2>/dev/null
    /usr/bin/openssl pkcs12 -export -name "$cn" -in "${prefix}.crt" -inkey "${prefix}.key" \
        -out "${prefix}.p12" -passout "pass:${kc_pass}" 2>/dev/null
    security create-keychain -p "$kc_pass" "$kc_path"
    security unlock-keychain -p "$kc_pass" "$kc_path"
    security import "${prefix}.p12" -P "$kc_pass" -T /usr/bin/codesign -T /usr/bin/security -f pkcs12 -k "$kc_path" >/dev/null
    security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$kc_pass" "$kc_path" >/dev/null
    TEMP_KEYCHAINS+=("$kc_path")
}

cert_fingerprint() {
    local cert_path=$1
    local algo=$2
    /usr/bin/openssl x509 -in "$cert_path" -noout -fingerprint "-${algo}" | sed 's/^.*=//' | tr -d ':[:space:]' | tr '[:lower:]' '[:upper:]'
}

extract_leaf_sha256() {
    local bundle_path=$1
    local extract_dir
    extract_dir=$(mktemp -d "$TMP_DIR/cert-check.XXXXXX")
    codesign -d --extract-certificates="$extract_dir/c-" "$bundle_path" >/dev/null 2>&1
    /usr/bin/openssl x509 -inform DER -in "$extract_dir/c-0" -noout -fingerprint -sha256 | sed 's/^.*=//' | tr -d ':[:space:]' | tr '[:lower:]' '[:upper:]'
}

# Build minimal arm64 binaries and test certificates/keychains.
BIN_DIR="$TMP_DIR/bins"
mkdir -p "$BIN_DIR"
printf 'int main(void) { return 0; }\n' > "$TMP_DIR/main.c"
cc -arch arm64 "$TMP_DIR/main.c" -o "$BIN_DIR/DemoApp"
cc -arch arm64 "$TMP_DIR/main.c" -o "$BIN_DIR/TestQuickLook"
printf '#!/bin/sh\nexit 0\n' > "$BIN_DIR/script-exec"
chmod 755 "$BIN_DIR/script-exec"
HAS_X86_64=false
if cc -arch x86_64 "$TMP_DIR/main.c" -o "$BIN_DIR/TestQuickLook-x86_64" >/dev/null 2>&1; then
    HAS_X86_64=true
fi

CERT_DIR="$TMP_DIR/certs"
SIGNING_DIR="$TMP_DIR/signing"
mkdir -p "$CERT_DIR" "$SIGNING_DIR"
APP_KC="$SIGNING_DIR/DemoApp.keychain-db"
FW_KC="$CERT_DIR/fw.keychain-db"
UNTRUSTED_KC="$CERT_DIR/untrusted.keychain-db"
APP_KC_PASS="apppass123"
FW_KC_PASS="fwpass123"
UNTRUSTED_KC_PASS="untrustedpass123"

make_cert_and_keychain "$CERT_DIR/app" "DemoApp Test Signing" "$APP_KC" "$APP_KC_PASS"
make_cert_and_keychain "$CERT_DIR/fw" "Sparkle Test Signing" "$FW_KC" "$FW_KC_PASS"
make_cert_and_keychain "$CERT_DIR/untrusted" "Untrusted Build Signing" "$UNTRUSTED_KC" "$UNTRUSTED_KC_PASS"

APP_SHA1=$(cert_fingerprint "$CERT_DIR/app.crt" sha1)
APP_SHA256=$(cert_fingerprint "$CERT_DIR/app.crt" sha256)
FW_SHA1=$(cert_fingerprint "$CERT_DIR/fw.crt" sha1)
FW_SHA256=$(cert_fingerprint "$CERT_DIR/fw.crt" sha256)
UNTRUSTED_SHA1=$(cert_fingerprint "$CERT_DIR/untrusted.crt" sha1)
UNTRUSTED_SHA256=$(cert_fingerprint "$CERT_DIR/untrusted.crt" sha256)

printf '%s\n' "$APP_SHA1" > "$SIGNING_DIR/identity.sha1"
printf '%s' "$APP_KC_PASS" > "$SIGNING_DIR/unlock"

while IFS= read -r kc_line; do
    [[ -n "$kc_line" ]] && ORIG_KEYCHAINS+=("$kc_line")
done < <(security list-keychains -d user | sed -E 's/^[[:space:]]*"//; s/"[[:space:]]*$//')
KEYCHAINS_MODIFIED=true
security list-keychains -d user -s "$APP_KC" "$FW_KC" "$UNTRUSTED_KC" ${ORIG_KEYCHAINS[@]+"${ORIG_KEYCHAINS[@]}"}

# Create a real signed Sparkle.framework fixture so its signature is preserved verbatim.
REAL_SPARKLE="$TMP_DIR/real-sparkle"
mkdir -p "$REAL_SPARKLE/Sparkle.framework/Versions/A/Resources"
cc -arch arm64 -dynamiclib -install_name "@rpath/Sparkle.framework/Versions/A/Sparkle" "$TMP_DIR/main.c" -o "$REAL_SPARKLE/Sparkle.framework/Versions/A/Sparkle"
cat > "$REAL_SPARKLE/Sparkle.framework/Versions/A/Resources/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>org.sparkle-project.Sparkle</string>
  <key>CFBundleExecutable</key><string>Sparkle</string>
  <key>CFBundleName</key><string>Sparkle</string>
  <key>CFBundlePackageType</key><string>FMWK</string>
</dict></plist>
EOF
ln -s A "$REAL_SPARKLE/Sparkle.framework/Versions/Current"
ln -s Versions/Current/Sparkle "$REAL_SPARKLE/Sparkle.framework/Sparkle"
ln -s Versions/Current/Resources "$REAL_SPARKLE/Sparkle.framework/Resources"
printf 'REAL_SPARKLE_LICENSE\n' > "$REAL_SPARKLE/LICENSE"
codesign --force --timestamp=none --keychain "$FW_KC" --sign "$FW_SHA1" "$REAL_SPARKLE/Sparkle.framework" >/dev/null

# Untrusted entitlements applied to the unsigned build artifact's .appex before release re-signing.
UNTRUSTED_ENTITLEMENTS="$TMP_DIR/untrusted-entitlements.plist"
cat > "$UNTRUSTED_ENTITLEMENTS" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>com.apple.security.app-sandbox</key><true/>
  <key>com.apple.security.network.client</key><true/>
  <key>com.apple.security.files.user-selected.read-write</key><true/>
  <key>com.apple.security.get-task-allow</key><true/>
</dict></plist>
EOF

REPO_DIR="$TMP_DIR/repo"
mkdir -p "$REPO_DIR/Resources"
write_host_plist "$REPO_DIR/Resources/Info.plist" "2.4.0" "42"

make_base_app() {
    local dest=$1
    mkdir -p "$dest/Contents/MacOS" "$dest/Contents/Resources"
    cp "$BIN_DIR/DemoApp" "$dest/Contents/MacOS/DemoApp"
    write_host_plist "$dest/Contents/Info.plist" "0.1.0" "1"
}

make_appex() {
    local host_app=$1
    local bundle_id=${2:-com.modainnovation.demoapp.quicklook}
    local ext_point=${3:-com.apple.quicklook.preview}
    local pkg_type=${4:-XPC!}
    local exec_name=${5:-TestQuickLook}
    local presign=${6:-false}
    local appex_dir="$host_app/Contents/PlugIns/TestQuickLook.appex"
    mkdir -p "$appex_dir/Contents/MacOS" "$appex_dir/Contents/Resources"
    write_appex_plist "$appex_dir/Contents/Info.plist" "$bundle_id" "$ext_point" "$pkg_type" "$exec_name" "0.1.0" "1"
    cp "$BIN_DIR/TestQuickLook" "$appex_dir/Contents/MacOS/TestQuickLook"
    if [[ "$presign" == true ]]; then
        security unlock-keychain -p "$UNTRUSTED_KC_PASS" "$UNTRUSTED_KC"
        codesign --force --timestamp=none --keychain "$UNTRUSTED_KC" \
            --entitlements "$UNTRUSTED_ENTITLEMENTS" \
            --sign "$UNTRUSTED_SHA1" "$appex_dir" >/dev/null
    fi
}

# --- Test 1: unpack-unsigned-app.sh positive & symlink negative tests ---
NO_PLUGIN_SRC="$TMP_DIR/unpack-no-plugin"
WITH_PLUGIN_SRC="$TMP_DIR/unpack-with-plugin"
make_base_app "$NO_PLUGIN_SRC/DemoApp.app"
make_base_app "$WITH_PLUGIN_SRC/DemoApp.app"
make_appex "$WITH_PLUGIN_SRC/DemoApp.app"

NO_PLUGIN_TAR="$TMP_DIR/no-plugin.tar.gz"
WITH_PLUGIN_TAR="$TMP_DIR/with-plugin.tar.gz"
COPYFILE_DISABLE=1 tar -czf "$NO_PLUGIN_TAR" -C "$NO_PLUGIN_SRC" "DemoApp.app"
COPYFILE_DISABLE=1 tar -czf "$WITH_PLUGIN_TAR" -C "$WITH_PLUGIN_SRC" "DemoApp.app"
NO_PLUGIN_SHA=$(shasum -a 256 "$NO_PLUGIN_TAR" | awk '{print tolower($1)}')
WITH_PLUGIN_SHA=$(shasum -a 256 "$WITH_PLUGIN_TAR" | awk '{print tolower($1)}')

UNPACK_NO_PLUGIN=$(bash "$UNPACK_SCRIPT" --archive "$NO_PLUGIN_TAR" --sha256 "$NO_PLUGIN_SHA" --dest "$TMP_DIR/up-none" --app-name "DemoApp")
[[ -d "$UNPACK_NO_PLUGIN" && ! -e "$UNPACK_NO_PLUGIN/Contents/PlugIns" ]] || fail "unpack without PlugIns failed"
UNPACK_WITH_PLUGIN=$(bash "$UNPACK_SCRIPT" --archive "$WITH_PLUGIN_TAR" --sha256 "$WITH_PLUGIN_SHA" --dest "$TMP_DIR/up-with" --app-name "DemoApp")
[[ -f "$UNPACK_WITH_PLUGIN/Contents/PlugIns/TestQuickLook.appex/Contents/MacOS/TestQuickLook" ]] || fail "unpack with valid .appex failed"

if [[ -x /usr/bin/python3 ]]; then
    PATH="/usr/bin:/bin" bash "$UNPACK_SCRIPT" --archive "$WITH_PLUGIN_TAR" --sha256 "$WITH_PLUGIN_SHA" --dest "$TMP_DIR/up-with-sys" --app-name "DemoApp" >/dev/null \
        || fail "system python3 unpack with valid .appex failed"
fi

python3 - "$TMP_DIR" <<'PY'
import io, os, plistlib, sys, tarfile

tmp = sys.argv[1]
plist_bytes = plistlib.dumps({
    "CFBundleName": "TestQuickLook",
    "CFBundleIdentifier": "com.modainnovation.demoapp.quicklook",
    "CFBundlePackageType": "XPC!",
    "CFBundleExecutable": "TestQuickLook",
    "CFBundleShortVersionString": "0.1.0",
    "CFBundleVersion": "1",
    "NSExtension": {"NSExtensionPointIdentifier": "com.apple.quicklook.preview"},
})

def make_tar(filename, entries):
    path = os.path.join(tmp, filename)
    with tarfile.open(path, "w:gz") as tf:
        for name, kind, payload in entries:
            ti = tarfile.TarInfo(name=name)
            if kind == "dir":
                ti.type = tarfile.DIRTYPE
                ti.mode = 0o755
                tf.addfile(ti)
            elif kind == "file":
                ti.size = len(payload)
                ti.mode = 0o755
                tf.addfile(ti, io.BytesIO(payload))
            elif kind == "sym":
                ti.type = tarfile.SYMTYPE
                ti.linkname = payload
                tf.addfile(ti)

base = [
    ("DemoApp.app/Contents/MacOS/DemoApp", "file", b"bin"),
    ("DemoApp.app/Contents/Resources/data.txt", "file", b"ok"),
]
appex_base = base + [
    ("DemoApp.app/Contents/PlugIns/TestQuickLook.appex/Contents/Info.plist", "file", plist_bytes),
    ("DemoApp.app/Contents/PlugIns/TestQuickLook.appex/Contents/MacOS/TestQuickLook", "file", b"ext"),
]

make_tar("evil-plugins-sym.tar.gz", base + [
    ("DemoApp.app/Contents/PlugIns", "sym", "Resources"),
])
make_tar("evil-appex-sym.tar.gz", base + [
    ("DemoApp.app/Contents/PlugIns/TestQuickLook.appex", "sym", "../Resources"),
])
make_tar("evil-appex-upper-sym.tar.gz", base + [
    ("DemoApp.app/Contents/PlugIns/TestQuickLook.APPEX", "sym", "../Resources"),
])
make_tar("evil-appex-contents-sym.tar.gz", base + [
    ("DemoApp.app/Contents/PlugIns/TestQuickLook.appex/Contents", "sym", "../../Resources"),
])
make_tar("evil-appex-macos-sym.tar.gz", base + [
    ("DemoApp.app/Contents/PlugIns/TestQuickLook.appex/Contents/Info.plist", "file", plist_bytes),
    ("DemoApp.app/Contents/PlugIns/TestQuickLook.appex/Contents/MacOS", "sym", "../../../Resources"),
])
make_tar("evil-appex-infoplist-sym.tar.gz", base + [
    ("DemoApp.app/Contents/PlugIns/TestQuickLook.appex/Contents/Info.plist", "sym", "../../../Resources/data.txt"),
    ("DemoApp.app/Contents/PlugIns/TestQuickLook.appex/Contents/MacOS/TestQuickLook", "file", b"ext"),
])
make_tar("evil-appex-codesig-sym.tar.gz", appex_base + [
    ("DemoApp.app/Contents/PlugIns/TestQuickLook.appex/Contents/_CodeSignature", "sym", "../../../Resources"),
])
make_tar("evil-appex-exec-sym.tar.gz", base + [
    ("DemoApp.app/Contents/PlugIns/TestQuickLook.appex/Contents/Info.plist", "file", plist_bytes),
    ("DemoApp.app/Contents/PlugIns/TestQuickLook.appex/Contents/MacOS/TestQuickLook", "sym", "../../../../Resources/data.txt"),
])
PY

for evil in \
    evil-plugins-sym.tar.gz \
    evil-appex-sym.tar.gz \
    evil-appex-upper-sym.tar.gz \
    evil-appex-contents-sym.tar.gz \
    evil-appex-macos-sym.tar.gz \
    evil-appex-infoplist-sym.tar.gz \
    evil-appex-codesig-sym.tar.gz \
    evil-appex-exec-sym.tar.gz; do
    evil_sha=$(shasum -a 256 "$TMP_DIR/$evil" | awk '{print tolower($1)}')
    if bash "$UNPACK_SCRIPT" --archive "$TMP_DIR/$evil" --sha256 "$evil_sha" --dest "$TMP_DIR/up-evil-$evil" --app-name "DemoApp" >/dev/null 2>&1; then
        fail "unpack-unsigned-app.sh accepted malicious archive: $evil"
    fi
    if [[ -x /usr/bin/python3 ]]; then
        if PATH="/usr/bin:/bin" bash "$UNPACK_SCRIPT" --archive "$TMP_DIR/$evil" --sha256 "$evil_sha" --dest "$TMP_DIR/up-evil-sys-$evil" --app-name "DemoApp" >/dev/null 2>&1; then
            fail "unpack-unsigned-app.sh (system python3) accepted malicious archive: $evil"
        fi
    fi
done
pass "unpack-unsigned-app.sh accepts valid PlugIns/.appex and blocks symlinks across all protected paths"

# --- Test 2: sign-and-package.sh positive — App without Contents/PlugIns/ (no regression) ---
UNSIGNED_NO_PLUGIN="$TMP_DIR/sign-no-plugin-src/DemoApp.app"
make_base_app "$UNSIGNED_NO_PLUGIN"
OUT_NO_PLUGIN="$TMP_DIR/out-no-plugin"
security unlock-keychain -p "$APP_KC_PASS" "$APP_KC"
(
    cd "$REPO_DIR" || exit 1
    MODA_OUTPUT_DIR="$OUT_NO_PLUGIN" \
    bash "$SIGN_SCRIPT" --unsigned-app "$UNSIGNED_NO_PLUGIN" --sparkle-dir "$REAL_SPARKLE" \
        --refresh-info-plist --keychain "$APP_KC" --pin-leaf-sha1 "$APP_SHA1" \
        --expected-cert-sha256 "$APP_SHA256"
) >/dev/null
codesign --verify --strict --deep "$OUT_NO_PLUGIN/DemoApp.app"
[[ ! -e "$OUT_NO_PLUGIN/DemoApp.app/Contents/PlugIns" ]] || fail "unexpected PlugIns directory created"
[[ "$(extract_leaf_sha256 "$OUT_NO_PLUGIN/DemoApp.app")" == "$APP_SHA256" ]] || fail "outer app cert mismatch"
[[ "$(extract_leaf_sha256 "$OUT_NO_PLUGIN/DemoApp.app/Contents/Frameworks/Sparkle.framework")" == "$FW_SHA256" ]] || fail "Sparkle cert was not preserved"
pass "sign-and-package.sh signs app without Contents/PlugIns/ with no regression"

# --- Test 3a: sign-and-package.sh positive — --pin-leaf-sha1 + --keychain + com.apple.quicklook.preview ---
UNSIGNED_WITH_APPEX="$TMP_DIR/sign-with-appex-src/DemoApp.app"
make_base_app "$UNSIGNED_WITH_APPEX"
make_appex "$UNSIGNED_WITH_APPEX" "com.modainnovation.demoapp.quicklook" "com.apple.quicklook.preview" "XPC!" "TestQuickLook" true

# Confirm untrusted extra entitlements are present on input before re-signing.
INPUT_ENT="$TMP_DIR/input-entitlements.plist"
codesign -d --entitlements - --xml "$UNSIGNED_WITH_APPEX/Contents/PlugIns/TestQuickLook.appex" > "$INPUT_ENT" 2>/dev/null
python3 - "$INPUT_ENT" <<'PY'
import plistlib, sys
data = plistlib.loads(open(sys.argv[1], "rb").read())
assert data.get("com.apple.security.network.client") is True, data
assert data.get("com.apple.security.get-task-allow") is True, data
PY
[[ "$(extract_leaf_sha256 "$UNSIGNED_WITH_APPEX/Contents/PlugIns/TestQuickLook.appex")" == "$UNTRUSTED_SHA256" ]] \
    || fail "expected input .appex to be pre-signed with untrusted cert"

OUT_WITH_APPEX="$TMP_DIR/out-with-appex"
security unlock-keychain -p "$APP_KC_PASS" "$APP_KC"
(
    cd "$REPO_DIR" || exit 1
    MODA_OUTPUT_DIR="$OUT_WITH_APPEX" \
    bash "$SIGN_SCRIPT" --unsigned-app "$UNSIGNED_WITH_APPEX" --sparkle-dir "$REAL_SPARKLE" \
        --refresh-info-plist --keychain "$APP_KC" --pin-leaf-sha1 "$APP_SHA1" \
        --expected-cert-sha256 "$APP_SHA256"
) >/dev/null

SIGNED_APPEX="$OUT_WITH_APPEX/DemoApp.app/Contents/PlugIns/TestQuickLook.appex"
[[ "$(plutil -extract CFBundleShortVersionString raw "$SIGNED_APPEX/Contents/Info.plist")" == "2.4.0" ]] \
    || fail ".appex CFBundleShortVersionString was not stamped to host version 2.4.0"
[[ "$(plutil -extract CFBundleVersion raw "$SIGNED_APPEX/Contents/Info.plist")" == "42" ]] \
    || fail ".appex CFBundleVersion was not stamped to host build 42"
codesign --verify --strict --deep "$OUT_WITH_APPEX/DemoApp.app"
codesign --verify --strict --deep "$SIGNED_APPEX"
APPEX_REQ="identifier \"com.modainnovation.demoapp.quicklook\" and certificate leaf = H\"${APP_SHA1}\""
codesign --verify --strict -R="$APPEX_REQ" "$SIGNED_APPEX"
ACTUAL_APPEX_SHA256=$(extract_leaf_sha256 "$SIGNED_APPEX")
[[ "$ACTUAL_APPEX_SHA256" == "$APP_SHA256" && "$ACTUAL_APPEX_SHA256" != "$UNTRUSTED_SHA256" ]] \
    || fail ".appex leaf cert SHA-256 mismatch: $ACTUAL_APPEX_SHA256"
[[ "$(extract_leaf_sha256 "$OUT_WITH_APPEX/DemoApp.app/Contents/Frameworks/Sparkle.framework")" == "$FW_SHA256" ]] \
    || fail "Sparkle cert was not preserved when signing app with .appex"

SIGNED_ENT="$TMP_DIR/signed-entitlements.plist"
codesign -d --entitlements - --xml "$SIGNED_APPEX" > "$SIGNED_ENT" 2>/dev/null
python3 - "$SIGNED_ENT" <<'PY'
import plistlib, sys
raw = open(sys.argv[1], "rb").read()
assert raw.strip(), "signed .appex entitlements empty"
data = plistlib.loads(raw)
assert data == {"com.apple.security.app-sandbox": True} and data["com.apple.security.app-sandbox"] is True, data
PY
pass "sign-and-package.sh stamps versions, re-signs .appex with pinned cert, preserves Sparkle, and strips extra entitlements"

# --- Test 3b: sign-and-package.sh positive — local $MODA_SIGNING_DIR keychain path + com.apple.quicklook.thumbnail ---
UNSIGNED_THUMB="$TMP_DIR/sign-thumb-src/DemoApp.app"
make_base_app "$UNSIGNED_THUMB"
make_appex "$UNSIGNED_THUMB" "com.modainnovation.demoapp.thumbnail" "com.apple.quicklook.thumbnail" "XPC!" "TestQuickLook" true

OUT_THUMB="$TMP_DIR/out-thumb"
security lock-keychain "$APP_KC"
(
    cd "$REPO_DIR" || exit 1
    MODA_SIGNING_DIR="$SIGNING_DIR" \
    MODA_OUTPUT_DIR="$OUT_THUMB" \
    bash "$SIGN_SCRIPT" --unsigned-app "$UNSIGNED_THUMB" --sparkle-dir "$REAL_SPARKLE" \
        --refresh-info-plist --expected-cert-sha256 "$APP_SHA256"
) >/dev/null

SIGNED_THUMB="$OUT_THUMB/DemoApp.app/Contents/PlugIns/TestQuickLook.appex"
[[ "$(plutil -extract CFBundleShortVersionString raw "$SIGNED_THUMB/Contents/Info.plist")" == "2.4.0" ]] || fail "thumbnail .appex short version mismatch"
[[ "$(plutil -extract CFBundleVersion raw "$SIGNED_THUMB/Contents/Info.plist")" == "42" ]] || fail "thumbnail .appex build version mismatch"
codesign --verify --strict --deep "$OUT_THUMB/DemoApp.app"
codesign --verify --strict --deep "$SIGNED_THUMB"
codesign --verify --strict -R="identifier \"com.modainnovation.demoapp.thumbnail\" and certificate leaf = H\"${APP_SHA1}\"" "$SIGNED_THUMB"
[[ "$(extract_leaf_sha256 "$SIGNED_THUMB")" == "$APP_SHA256" ]] || fail "thumbnail .appex cert mismatch"
[[ "$(extract_leaf_sha256 "$OUT_THUMB/DemoApp.app")" == "$APP_SHA256" ]] || fail "outer app cert mismatch in local keychain mode"
codesign -d --entitlements - --xml "$SIGNED_THUMB" > "$SIGNED_ENT" 2>/dev/null
python3 - "$SIGNED_ENT" <<'PY'
import plistlib, sys
data = plistlib.loads(open(sys.argv[1], "rb").read())
assert data == {"com.apple.security.app-sandbox": True} and data["com.apple.security.app-sandbox"] is True, data
PY
pass "sign-and-package.sh local keychain path signs thumbnail .appex and outer .app without mode drift"

# --- Test 3c: sign-and-package.sh --sign-identity path (structured codesign/hdiutil shims) ---
SHIMS="$TMP_DIR/shims"
SIGN_JSONL="$TMP_DIR/sign-identity.jsonl"
mkdir -p "$SHIMS"
cat > "$SHIMS/codesign" <<'SHIM'
#!/bin/bash
python3 -c 'import json,sys; print(json.dumps(sys.argv[1:]))' codesign "$@" >> "$SIGN_JSONL"
if [[ "${1:-}" == "-d" && "${2:-}" == "--entitlements" ]]; then
    if [[ "${MOCK_EXTRA_ENTITLEMENT:-false}" == "true" ]]; then
        cat <<'XML'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>com.apple.security.app-sandbox</key><true/>
  <key>com.apple.security.network.client</key><true/>
</dict></plist>
XML
    else
        cat <<'XML'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>com.apple.security.app-sandbox</key><true/>
</dict></plist>
XML
    fi
fi
exit 0
SHIM
cat > "$SHIMS/hdiutil" <<'SHIM'
#!/bin/bash
if [[ "${1:-}" == "create" ]]; then
    printf 'fake-dmg-bytes' > "${@: -1}"
fi
exit 0
SHIM
chmod +x "$SHIMS/codesign" "$SHIMS/hdiutil"

: > "$SIGN_JSONL"
(
    cd "$REPO_DIR" || exit 1
    PATH="$SHIMS:$PATH" \
    SIGN_JSONL="$SIGN_JSONL" \
    MODA_OUTPUT_DIR="$TMP_DIR/out-identity" \
    MODA_SIGN_IDENTITY="Developer ID Application: Test" \
    bash "$SIGN_SCRIPT" --unsigned-app "$UNSIGNED_WITH_APPEX" --sparkle-dir "$REAL_SPARKLE" --refresh-info-plist
) >/dev/null

python3 - "$SIGN_JSONL" <<'PY'
import json, sys
calls = [json.loads(line) for line in open(sys.argv[1]) if line.strip()]
force_calls = [c for c in calls if c[0] == "codesign" and "--force" in c]
assert len(force_calls) == 2, force_calls
ext_call, app_call = force_calls
for flag in ("--options", "runtime", "--timestamp", "--entitlements"):
    assert flag in ext_call, ext_call
assert ext_call[-1].endswith("/TestQuickLook.appex"), ext_call
assert "--options" in app_call and "runtime" in app_call and "--timestamp" in app_call, app_call
assert "--entitlements" not in app_call, app_call
assert app_call[-1].endswith("/DemoApp.app"), app_call
PY
pass "sign-and-package.sh --sign-identity signs .appex with hardened runtime and entitlements before outer .app"

# --- Test 4: sign-and-package.sh security negative tests ---
SENTINEL_FILE="$TMP_DIR/sentinel.txt"
SENTINEL_DIR="$TMP_DIR/sentinel-dir"
mkdir -p "$SENTINEL_DIR"
printf 'KEEP_INTACT' > "$SENTINEL_FILE"
printf 'KEEP_DIR_INTACT' > "$SENTINEL_DIR/marker.txt"

run_sign_expect_fail() {
    local label=$1
    local src_app=$2
    local extra_args=("${@:3}")
    if (
        cd "$REPO_DIR" || exit 1
        MODA_OUTPUT_DIR="$TMP_DIR/out-neg-${label}" \
        bash "$SIGN_SCRIPT" --unsigned-app "$src_app" --sparkle-dir "$REAL_SPARKLE" \
            --refresh-info-plist --keychain "$APP_KC" --pin-leaf-sha1 "$APP_SHA1" \
            ${extra_args[@]+"${extra_args[@]}"}
    ) >/dev/null 2>&1; then
        fail "sign-and-package.sh accepted negative case: $label"
    fi
}

# 4a: Symlink checks on PlugIns, .appex (valid target + dangling), Contents, MacOS, Info.plist, _CodeSignature, executable
for sym_case in plugins appex-valid appex-dangling contents macos infoplist codesig exec; do
    NEG_APP="$TMP_DIR/neg-sym-${sym_case}/DemoApp.app"
    make_base_app "$NEG_APP"
    make_appex "$NEG_APP"
    case "$sym_case" in
        plugins)
            rm -rf -- "$NEG_APP/Contents/PlugIns"
            ln -s "$SENTINEL_DIR" "$NEG_APP/Contents/PlugIns"
            ;;
        appex-valid)
            rm -rf -- "$NEG_APP/Contents/PlugIns/TestQuickLook.appex"
            ln -s "$SENTINEL_DIR" "$NEG_APP/Contents/PlugIns/TestQuickLook.appex"
            ;;
        appex-dangling)
            rm -rf -- "$NEG_APP/Contents/PlugIns/TestQuickLook.appex"
            ln -s "$TMP_DIR/does-not-exist.appex" "$NEG_APP/Contents/PlugIns/TestQuickLook.appex"
            ;;
        contents)
            mv "$NEG_APP/Contents/PlugIns/TestQuickLook.appex/Contents" "$TMP_DIR/neg-sym-${sym_case}/RealContents"
            ln -s "$TMP_DIR/neg-sym-${sym_case}/RealContents" "$NEG_APP/Contents/PlugIns/TestQuickLook.appex/Contents"
            ;;
        macos)
            mv "$NEG_APP/Contents/PlugIns/TestQuickLook.appex/Contents/MacOS" "$TMP_DIR/neg-sym-${sym_case}/RealMacOS"
            ln -s "$TMP_DIR/neg-sym-${sym_case}/RealMacOS" "$NEG_APP/Contents/PlugIns/TestQuickLook.appex/Contents/MacOS"
            ;;
        infoplist)
            rm -f -- "$NEG_APP/Contents/PlugIns/TestQuickLook.appex/Contents/Info.plist"
            ln -s "$SENTINEL_FILE" "$NEG_APP/Contents/PlugIns/TestQuickLook.appex/Contents/Info.plist"
            ;;
        codesig)
            ln -s "$SENTINEL_DIR" "$NEG_APP/Contents/PlugIns/TestQuickLook.appex/Contents/_CodeSignature"
            ;;
        exec)
            rm -f -- "$NEG_APP/Contents/PlugIns/TestQuickLook.appex/Contents/MacOS/TestQuickLook"
            ln -s "$BIN_DIR/TestQuickLook" "$NEG_APP/Contents/PlugIns/TestQuickLook.appex/Contents/MacOS/TestQuickLook"
            ;;
    esac
    run_sign_expect_fail "sym-${sym_case}" "$NEG_APP"
done
[[ "$(cat "$SENTINEL_FILE")" == "KEEP_INTACT" ]] || fail "sentinel file was modified via symlink"
[[ "$(cat "$SENTINEL_DIR/marker.txt")" == "KEEP_DIR_INTACT" ]] || fail "sentinel directory was modified via symlink"

# 4b: CFBundleIdentifier validation
for bad_id in \
    'com.evil.demoapp.quicklook' \
    'com.modainnovation.demoapp' \
    'com.modainnovation.demoapp2.quicklook' \
    'com.modainnovation.demoapp..quicklook' \
    'com.modainnovation.demoapp.ql" or true'; do
    NEG_APP="$TMP_DIR/neg-id-$(printf '%s' "$bad_id" | cksum | awk '{print $1}')/DemoApp.app"
    make_base_app "$NEG_APP"
    make_appex "$NEG_APP" "$bad_id"
    run_sign_expect_fail "id-$(printf '%s' "$bad_id" | cksum | awk '{print $1}')" "$NEG_APP"
done

# 4c: CFBundlePackageType validation
NEG_PKG="$TMP_DIR/neg-pkg/DemoApp.app"
make_base_app "$NEG_PKG"
make_appex "$NEG_PKG" "com.modainnovation.demoapp.quicklook" "com.apple.quicklook.preview" "APPL"
run_sign_expect_fail "pkg-appl" "$NEG_PKG"

# 4d: NSExtensionPointIdentifier allowlist & missing NSExtension
for bad_point in "com.apple.FinderSync" "com.apple.share-services"; do
    NEG_POINT="$TMP_DIR/neg-point-${bad_point##*.}/DemoApp.app"
    make_base_app "$NEG_POINT"
    make_appex "$NEG_POINT" "com.modainnovation.demoapp.quicklook" "$bad_point"
    run_sign_expect_fail "point-${bad_point##*.}" "$NEG_POINT"
done
NEG_NO_EXT="$TMP_DIR/neg-no-nsext/DemoApp.app"
make_base_app "$NEG_NO_EXT"
make_appex "$NEG_NO_EXT"
plutil -remove NSExtension "$NEG_NO_EXT/Contents/PlugIns/TestQuickLook.appex/Contents/Info.plist"
run_sign_expect_fail "missing-nsextension" "$NEG_NO_EXT"

# 4e: CFBundleExecutable path safety and non-arm64 binaries
for bad_exec in "../MacOS/DemoApp" "sub/bin"; do
    NEG_EXEC="$TMP_DIR/neg-exec-$(printf '%s' "$bad_exec" | cksum | awk '{print $1}')/DemoApp.app"
    make_base_app "$NEG_EXEC"
    make_appex "$NEG_EXEC" "com.modainnovation.demoapp.quicklook" "com.apple.quicklook.preview" "XPC!" "$bad_exec"
    run_sign_expect_fail "exec-$(printf '%s' "$bad_exec" | cksum | awk '{print $1}')" "$NEG_EXEC"
done

NEG_SCRIPT="$TMP_DIR/neg-script/DemoApp.app"
make_base_app "$NEG_SCRIPT"
make_appex "$NEG_SCRIPT"
cp "$BIN_DIR/script-exec" "$NEG_SCRIPT/Contents/PlugIns/TestQuickLook.appex/Contents/MacOS/TestQuickLook"
run_sign_expect_fail "exec-script" "$NEG_SCRIPT"

if [[ "$HAS_X86_64" == true ]]; then
    NEG_X86="$TMP_DIR/neg-x86/DemoApp.app"
    make_base_app "$NEG_X86"
    make_appex "$NEG_X86"
    cp "$BIN_DIR/TestQuickLook-x86_64" "$NEG_X86/Contents/PlugIns/TestQuickLook.appex/Contents/MacOS/TestQuickLook"
    run_sign_expect_fail "exec-x86_64" "$NEG_X86"
fi

# 4f: Mismatched --expected-cert-sha256 (ensure keychain is unlocked so codesign reaches SHA-256 check without prompting)
security unlock-keychain -p "$APP_KC_PASS" "$APP_KC"
WRONG_CERT_STDERR="$TMP_DIR/wrong-cert.stderr"
if (
    cd "$REPO_DIR" || exit 1
    MODA_OUTPUT_DIR="$TMP_DIR/out-neg-wrong-cert-sha256" \
    bash "$SIGN_SCRIPT" --unsigned-app "$UNSIGNED_WITH_APPEX" --sparkle-dir "$REAL_SPARKLE" \
        --refresh-info-plist --keychain "$APP_KC" --pin-leaf-sha1 "$APP_SHA1" \
        --expected-cert-sha256 "$FW_SHA256"
) >/dev/null 2>"$WRONG_CERT_STDERR"; then
    fail "sign-and-package.sh accepted mismatched --expected-cert-sha256"
fi
grep -q 'SHA-256' "$WRONG_CERT_STDERR" || fail "wrong-cert-sha256 failed for unexpected reason: $(cat "$WRONG_CERT_STDERR")"

# 4g: Post-sign entitlement verification rejects unexpected extra entitlements
if (
    cd "$REPO_DIR" || exit 1
    PATH="$SHIMS:$PATH" \
    SIGN_JSONL="$SIGN_JSONL" \
    MOCK_EXTRA_ENTITLEMENT=true \
    MODA_OUTPUT_DIR="$TMP_DIR/out-extra-ent" \
    MODA_SIGN_IDENTITY="Developer ID Application: Test" \
    bash "$SIGN_SCRIPT" --unsigned-app "$UNSIGNED_WITH_APPEX" --sparkle-dir "$REAL_SPARKLE" --refresh-info-plist
) >/dev/null 2>&1; then
    fail "sign-and-package.sh accepted extra post-sign .appex entitlement"
fi
pass "sign-and-package.sh rejects symlinks, invalid bundle IDs/package types/extension points/executables, wrong certs, and extra entitlements"

echo "ALL APPEX SIGNING TESTS PASSED"
