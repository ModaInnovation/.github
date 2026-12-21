#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
LIB_SCRIPT="$ROOT_DIR/scripts/macos/lib.sh"
PREPARE_SIGNING="$ROOT_DIR/scripts/macos/prepare-signing.sh"
UNPACK_SCRIPT="$ROOT_DIR/scripts/macos/unpack-unsigned-app.sh"
SIGN_SCRIPT="$ROOT_DIR/scripts/macos/sign-and-package.sh"

TMP_DIR=$(mktemp -d)
cleanup() {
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

write_plist() {
    local dest=$1 app_name=$2 bundle_id=$3 version=${4:-1.0.0}
    cat > "$dest" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>${app_name}</string>
  <key>CFBundleIdentifier</key><string>${bundle_id}</string>
  <key>CFBundleShortVersionString</key><string>${version}</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
</dict>
</plist>
EOF
}

# --- Test 1: lib.sh CFBundleIdentifier & CFBundleName validation ---
LIB_REPO="$TMP_DIR/lib-repo"
mkdir -p "$LIB_REPO/Resources"

for valid_id in "com.modainnovation.modabar" "com.modashot.capture" "io.example-1.app-2"; do
    write_plist "$LIB_REPO/Resources/Info.plist" "modaBar" "$valid_id"
    (
        cd "$LIB_REPO" || exit 1
        # shellcheck source=lib.sh
        source "$LIB_SCRIPT"
        moda_load_config
        [[ "$MODA_BUNDLE_ID" == "$valid_id" ]]
    ) || fail "lib.sh rejected valid CFBundleIdentifier: $valid_id"
done

for bad_id in 'com.bad" or true' 'com.bad..id' 'singlelabel' 'com.bad_under' '.com.leading' 'com.trailing.' 'com.space id' 'com.-dash.app'; do
    write_plist "$LIB_REPO/Resources/Info.plist" "modaBar" "$bad_id"
    if (
        cd "$LIB_REPO" || exit 1
        # shellcheck source=lib.sh
        source "$LIB_SCRIPT"
        moda_load_config
    ) >/dev/null 2>&1; then
        fail "lib.sh accepted invalid CFBundleIdentifier: $bad_id"
    fi
done

write_plist "$LIB_REPO/Resources/Info.plist" "bad..name" "com.modainnovation.modabar"
if (
    cd "$LIB_REPO" || exit 1
    # shellcheck source=lib.sh
    source "$LIB_SCRIPT"
    moda_load_config
) >/dev/null 2>&1; then
    fail "lib.sh accepted '..' in CFBundleName"
fi
pass "lib.sh validates CFBundleIdentifier regex and rejects '..' in app name"

# --- Test 2: [L1] prepare-signing.sh enforces absolute/non-traversal signing dir outside GITHUB_WORKSPACE ---
write_plist "$LIB_REPO/Resources/Info.plist" "modaBar" "com.modainnovation.modabar"
mkdir -p "$LIB_REPO/sub"
ln -s "$LIB_REPO/sub" "$TMP_DIR/workspace-symlink"

for bad_signing_dir in \
    "$LIB_REPO/.build/signing" \
    ".build/signing" \
    "$TMP_DIR/../signing" \
    "$TMP_DIR/workspace-symlink"; do
    if (
        cd "$LIB_REPO" || exit 1
        GITHUB_ACTIONS=true \
        GITHUB_WORKSPACE="$LIB_REPO" \
        RUNNER_TEMP="$TMP_DIR/runner-temp" \
        MODA_SIGNING_DIR="$bad_signing_dir" \
        KEYCHAIN_BASE64="dGVzdA==" \
        KEYCHAIN_PASSWORD="pw" \
        SPARKLE_KEY="key" \
        SIGNING_CERT_SHA256="0000000000000000000000000000000000000000000000000000000000000000" \
        bash "$PREPARE_SIGNING"
    ) >/dev/null 2>&1; then
        fail "prepare-signing.sh should reject unsafe CI MODA_SIGNING_DIR: $bad_signing_dir"
    fi
done
pass "prepare-signing.sh rejects workspace, relative, '..', and symlinked-workspace signing dirs in CI"

# --- Test 3: [H1] unpack-unsigned-app.sh blocks chained symlink escapes, hardlinks & critical-path symlinks ---
VALID_SRC="$TMP_DIR/valid-src"
mkdir -p "$VALID_SRC/TestApp.app/Contents/MacOS" "$VALID_SRC/TestApp.app/Contents/Resources"
printf '#!/bin/sh\nexit 0\n' > "$VALID_SRC/TestApp.app/Contents/MacOS/TestApp"
chmod 755 "$VALID_SRC/TestApp.app/Contents/MacOS/TestApp"
printf 'hello' > "$VALID_SRC/TestApp.app/Contents/Resources/data.txt"
ln -s data.txt "$VALID_SRC/TestApp.app/Contents/Resources/internal-link.txt"

VALID_TAR="$TMP_DIR/valid.tar.gz"
COPYFILE_DISABLE=1 tar -czf "$VALID_TAR" -C "$VALID_SRC" "TestApp.app"
VALID_SHA=$(shasum -a 256 "$VALID_TAR" | awk '{print tolower($1)}')

UNPACK_OUT=$(bash "$UNPACK_SCRIPT" --archive "$VALID_TAR" --sha256 "$VALID_SHA" --dest "$TMP_DIR/unpacked" --app-name "TestApp")
[[ "$UNPACK_OUT" == "$TMP_DIR/unpacked/TestApp.app" ]] || fail "unexpected unpack output: $UNPACK_OUT"
[[ -f "$UNPACK_OUT/Contents/MacOS/TestApp" ]] || fail "unpacked executable missing"
[[ -L "$UNPACK_OUT/Contents/Resources/internal-link.txt" ]] || fail "valid internal symlink missing"

# Also verify valid unpack specifically under macOS system /usr/bin/python3 (3.9.x)
if [[ -x /usr/bin/python3 ]]; then
    UNPACK_SYS_OUT=$(PATH="/usr/bin:/bin" bash "$UNPACK_SCRIPT" --archive "$VALID_TAR" --sha256 "$VALID_SHA" --dest "$TMP_DIR/unpacked-sys" --app-name "TestApp")
    [[ "$UNPACK_SYS_OUT" == "$TMP_DIR/unpacked-sys/TestApp.app" ]] || fail "unexpected system-python3 unpack output: $UNPACK_SYS_OUT"
fi

if bash "$UNPACK_SCRIPT" --archive "$VALID_TAR" --sha256 "0000000000000000000000000000000000000000000000000000000000000000" --dest "$TMP_DIR/unpacked-bad-sha" --app-name "TestApp" >/dev/null 2>&1; then
    fail "unpack-unsigned-app.sh accepted mismatched SHA-256"
fi

# Generate malicious tarballs:
# - path traversal, absolute path, outside bundle, direct escaping symlink
# - chained relative symlink escape (bypassed Python 3.9 tarfile.extract without filter)
# - hardlink
# - critical bundle paths as symlinks (Frameworks, Sparkle-LICENSE.txt, Info.plist, Contents)
# - symlink-to-symlink chain
python3 - "$TMP_DIR" <<'PY'
import io, os, sys, tarfile

tmp = sys.argv[1]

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
            elif kind == "lnk":
                ti.type = tarfile.LNKTYPE
                ti.linkname = payload
                tf.addfile(ti)

base = [
    ("TestApp.app/Contents/MacOS/TestApp", "file", b"bin"),
    ("TestApp.app/Contents/Resources/data.txt", "file", b"ok"),
]

make_tar("evil-traversal.tar.gz", base + [
    ("TestApp.app/Contents/../../evil.txt", "file", b"pwn"),
])
make_tar("evil-abs.tar.gz", base + [
    ("/tmp/evil.txt", "file", b"pwn"),
])
make_tar("evil-outside.tar.gz", base + [
    ("Other.app/evil.txt", "file", b"pwn"),
])
make_tar("evil-symlink.tar.gz", base + [
    ("TestApp.app/Contents/Resources/escape", "sym", "../../../etc/passwd"),
])
make_tar("evil-chained-symlink.tar.gz", base + [
    ("TestApp.app/Contents/Resources/d1/d2", "dir", b""),
    ("TestApp.app/Contents/Resources/d1/d2/s1", "sym", "../../.."),
    ("TestApp.app/Contents/Resources/d1/d2/s1/s2", "sym", "../../.."),
    ("TestApp.app/Contents/Resources/d1/d2/s1/s2/pwned-chained.txt", "file", b"escaped"),
])
make_tar("evil-hardlink.tar.gz", base + [
    ("TestApp.app/Contents/Resources/hl", "lnk", "TestApp.app/Contents/MacOS/TestApp"),
])
make_tar("evil-frameworks-symlink.tar.gz", base + [
    ("TestApp.app/Contents/Frameworks", "sym", "Resources"),
])
make_tar("evil-license-symlink.tar.gz", base + [
    ("TestApp.app/Contents/Resources/Sparkle-LICENSE.txt", "sym", "data.txt"),
])
make_tar("evil-infoplist-symlink.tar.gz", base + [
    ("TestApp.app/Contents/Info.plist", "sym", "Resources/data.txt"),
])
make_tar("evil-sym-to-sym.tar.gz", base + [
    ("TestApp.app/Contents/Resources/s1", "sym", "data.txt"),
    ("TestApp.app/Contents/Resources/s2", "sym", "s1"),
])
PY

EVIL_DEST_ROOT="$TMP_DIR/evil-unpack-sandbox/nested"
mkdir -p "$EVIL_DEST_ROOT"
for evil in \
    evil-traversal.tar.gz \
    evil-abs.tar.gz \
    evil-outside.tar.gz \
    evil-symlink.tar.gz \
    evil-chained-symlink.tar.gz \
    evil-hardlink.tar.gz \
    evil-frameworks-symlink.tar.gz \
    evil-license-symlink.tar.gz \
    evil-infoplist-symlink.tar.gz \
    evil-sym-to-sym.tar.gz; do
    evil_sha=$(shasum -a 256 "$TMP_DIR/$evil" | awk '{print tolower($1)}')
    if bash "$UNPACK_SCRIPT" --archive "$TMP_DIR/$evil" --sha256 "$evil_sha" --dest "$EVIL_DEST_ROOT/$evil" --app-name "TestApp" >/dev/null 2>&1; then
        fail "unpack-unsigned-app.sh accepted malicious archive: $evil"
    fi
    if [[ -x /usr/bin/python3 ]]; then
        if PATH="/usr/bin:/bin" bash "$UNPACK_SCRIPT" --archive "$TMP_DIR/$evil" --sha256 "$evil_sha" --dest "$EVIL_DEST_ROOT/sys-$evil" --app-name "TestApp" >/dev/null 2>&1; then
            fail "unpack-unsigned-app.sh (system /usr/bin/python3) accepted malicious archive: $evil"
        fi
    fi
done
if [[ -n "$(find "$TMP_DIR/evil-unpack-sandbox" -name 'pwned-chained.txt')" ]]; then
    fail "chained symlink escape wrote pwned-chained.txt outside destination"
fi
pass "unpack-unsigned-app.sh blocks chained symlink escapes (incl. system python3), hardlinks, and critical-path symlinks"

# --- Test 4: build.sh --unsigned, copy_resource() traversal/symlink blocking, and globbing safety ---
BUILD_REPO="$TMP_DIR/build-repo"
mkdir -p "$BUILD_REPO/Resources/en.lproj" "$BUILD_REPO/fake-bin" "$TMP_DIR/outside"
printf 'secret' > "$TMP_DIR/outside/leak.txt"
printf 'ok' > "$BUILD_REPO/Resources/good.txt"
printf '"k" = "v";\n' > "$BUILD_REPO/Resources/en.lproj/Localizable.strings"
ln -s "$TMP_DIR/outside/leak.txt" "$BUILD_REPO/Resources/symlink-leak.txt"
write_plist "$BUILD_REPO/Resources/Info.plist" "DemoApp" "com.modainnovation.demoapp" "1.0.0"

# Minimal 16x16 valid PNG for icon generation
python3 - "$BUILD_REPO/Resources/DemoApp.png" <<'PY'
import struct, sys, zlib
def chunk(tag, data):
    return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xffffffff)
w = h = 16
raw = b"".join(b"\x00" + b"\x00\x80\xff\xff" * w for _ in range(h))
png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b"")
with open(sys.argv[1], "wb") as fh:
    fh.write(png)
PY

# Tiny arm64 executable for MODA_PREBUILT
cat > "$TMP_DIR/main.c" <<'EOF'
int main(void) { return 0; }
EOF
cc -arch arm64 "$TMP_DIR/main.c" -o "$BUILD_REPO/fake-bin/DemoApp"

MOCK_SCRIPTS="$TMP_DIR/mock-scripts"
cp -R "$ROOT_DIR/scripts/macos" "$MOCK_SCRIPTS"
cat > "$MOCK_SCRIPTS/sparkle.sh" <<'EOF'
#!/bin/bash
d=$(mktemp -d)
mkdir -p "$d/Sparkle.framework" "$d/bin"
printf 'FRESH_SPARKLE_LICENSE\n' > "$d/LICENSE"
printf 'fresh-fw\n' > "$d/Sparkle.framework/Sparkle"
printf '%s\n' "$d"
EOF
chmod +x "$MOCK_SCRIPTS/sparkle.sh"

# 4a: --unsigned builds .app without signing credentials or Sparkle.framework
UNSIGNED_OUT=$(
    cd "$BUILD_REPO" || exit 1
    MODA_OUTPUT_DIR="$TMP_DIR/build-out" \
    MODA_SIGNING_DIR="$TMP_DIR/nonexistent-signing-dir" \
    MODA_PREBUILT="$BUILD_REPO/fake-bin/DemoApp" \
    MODA_EXTRA_RESOURCES="good.txt" \
    bash "$MOCK_SCRIPTS/build.sh" --unsigned
)
[[ "$UNSIGNED_OUT" == "$TMP_DIR/build-out/DemoApp.app" ]] || fail "unexpected unsigned build output: $UNSIGNED_OUT"
[[ -f "$UNSIGNED_OUT/Contents/MacOS/DemoApp" ]] || fail "unsigned .app missing executable"
[[ -f "$UNSIGNED_OUT/Contents/Resources/good.txt" ]] || fail "unsigned .app missing good.txt"
[[ ! -d "$UNSIGNED_OUT/Contents/Frameworks/Sparkle.framework" ]] || fail "unsigned .app must not embed Sparkle.framework"
[[ ! -e "$TMP_DIR/build-out/DemoApp-1.0.0-arm64.dmg" ]] || fail "unsigned build must not create DMG"

# 4b: copy_resource rejects '..' traversal, absolute paths, and symlinks
for bad_res in "../outside/leak.txt" "en.lproj/../../outside/leak.txt" "/etc/hosts" "symlink-leak.txt"; do
    if (
        cd "$BUILD_REPO" || exit 1
        MODA_OUTPUT_DIR="$TMP_DIR/build-bad" \
        MODA_SIGNING_DIR="$TMP_DIR/nonexistent-signing-dir" \
        MODA_PREBUILT="$BUILD_REPO/fake-bin/DemoApp" \
        MODA_EXTRA_RESOURCES="$bad_res" \
        bash "$MOCK_SCRIPTS/build.sh" --unsigned
    ) >/dev/null 2>&1; then
        fail "build.sh copy_resource accepted unsafe path: $bad_res"
    fi
done

# 4c: glob characters in MODA_EXTRA_RESOURCES are not expanded against cwd
touch "$BUILD_REPO/good.txt"
if (
    cd "$BUILD_REPO" || exit 1
    MODA_OUTPUT_DIR="$TMP_DIR/build-glob" \
    MODA_SIGNING_DIR="$TMP_DIR/nonexistent-signing-dir" \
    MODA_PREBUILT="$BUILD_REPO/fake-bin/DemoApp" \
    MODA_EXTRA_RESOURCES="*.txt" \
    bash "$MOCK_SCRIPTS/build.sh" --unsigned
) >/dev/null 2>&1; then
    fail "build.sh should not glob-expand '*.txt' in MODA_EXTRA_RESOURCES"
fi
pass "build.sh --unsigned works without signing secrets, blocks traversal/symlinks, and prevents glob expansion"

# --- Test 5: [M2/H1] sign-and-package.sh behavioral tests ---
SIGN_SHIMS="$TMP_DIR/sign-shims"
SIGN_CALL_LOG="$TMP_DIR/sign-calls.log"
FAKE_SPARKLE="$TMP_DIR/fake-sparkle"
mkdir -p "$SIGN_SHIMS" "$FAKE_SPARKLE/Sparkle.framework"
printf 'FRESH_SPARKLE_LICENSE\n' > "$FAKE_SPARKLE/LICENSE"
printf 'trusted-sparkle\n' > "$FAKE_SPARKLE/Sparkle.framework/Sparkle"

cat > "$SIGN_SHIMS/codesign" <<'SHIM'
#!/bin/bash
printf 'codesign %s\n' "$*" >> "$SIGN_CALL_LOG"
exit 0
SHIM
cat > "$SIGN_SHIMS/hdiutil" <<'SHIM'
#!/bin/bash
printf 'hdiutil %s\n' "$*" >> "$SIGN_CALL_LOG"
if [[ "${1:-}" == "create" ]]; then
    out="${@: -1}"
    printf 'fake-dmg-bytes' > "$out"
fi
exit 0
SHIM
chmod +x "$SIGN_SHIMS/codesign" "$SIGN_SHIMS/hdiutil"

# 5a: positive test — --refresh-info-plist replaces tampered Info.plist, cleans stale _CodeSignature & Sparkle.framework
POISONED_APP="$TMP_DIR/poisoned-unsigned/DemoApp.app"
mkdir -p "$POISONED_APP/Contents/_CodeSignature" "$POISONED_APP/Contents/Frameworks/Sparkle.framework"
ditto --noextattr --norsrc "$UNSIGNED_OUT" "$POISONED_APP"
write_plist "$POISONED_APP/Contents/Info.plist" "DemoApp" "com.modainnovation.demoapp" "9.9.9"
printf 'stale-sig' > "$POISONED_APP/Contents/_CodeSignature/CodeResources"
printf 'poisoned-fw' > "$POISONED_APP/Contents/Frameworks/Sparkle.framework/poisoned"
printf 'OLD_LICENSE' > "$POISONED_APP/Contents/Resources/Sparkle-LICENSE.txt"

: > "$SIGN_CALL_LOG"
SIGN_OUT_DIR="$TMP_DIR/signed-out"
SIGN_STDOUT=$(
    cd "$BUILD_REPO" || exit 1
    PATH="$SIGN_SHIMS:$PATH" \
    SIGN_CALL_LOG="$SIGN_CALL_LOG" \
    MODA_OUTPUT_DIR="$SIGN_OUT_DIR" \
    MODA_SIGN_IDENTITY="Developer ID Application: Test" \
    bash "$SIGN_SCRIPT" --unsigned-app "$POISONED_APP" --sparkle-dir "$FAKE_SPARKLE" --refresh-info-plist
)
[[ -d "$SIGN_OUT_DIR/DemoApp.app" ]] || fail "sign-and-package.sh did not produce signed DemoApp.app"
[[ -f "$SIGN_OUT_DIR/DemoApp-1.0.0-arm64.dmg" ]] || fail "sign-and-package.sh did not produce expected 1.0.0 DMG"
grep -Fq "$SIGN_OUT_DIR/DemoApp-1.0.0-arm64.dmg" <<< "$SIGN_STDOUT" || fail "missing DMG path in stdout"
[[ "$(plutil -extract CFBundleShortVersionString raw "$SIGN_OUT_DIR/DemoApp.app/Contents/Info.plist")" == "1.0.0" ]] \
    || fail "--refresh-info-plist failed to overwrite tampered Info.plist"
[[ ! -e "$SIGN_OUT_DIR/DemoApp.app/Contents/_CodeSignature/CodeResources" ]] \
    || fail "stale _CodeSignature was not cleaned"
[[ ! -e "$SIGN_OUT_DIR/DemoApp.app/Contents/Frameworks/Sparkle.framework/poisoned" ]] \
    || fail "poisoned Sparkle.framework was not cleaned"
[[ "$(cat "$SIGN_OUT_DIR/DemoApp.app/Contents/Resources/Sparkle-LICENSE.txt")" == "FRESH_SPARKLE_LICENSE" ]] \
    || fail "Sparkle-LICENSE.txt was not replaced with fresh trusted license"
grep -q 'codesign --force --options runtime --timestamp --sign' "$SIGN_CALL_LOG" || fail "codesign --force was not called"
grep -q 'codesign --verify --strict --deep' "$SIGN_CALL_LOG" || fail "codesign --verify was not called"
grep -q 'hdiutil create' "$SIGN_CALL_LOG" || fail "hdiutil create was not called"
grep -q 'hdiutil verify' "$SIGN_CALL_LOG" || fail "hdiutil verify was not called"

# 5b: negative tests — sign-and-package.sh rejects symlinks on critical bundle paths without clobbering targets
SENTINEL_FILE="$TMP_DIR/sentinel.txt"
SENTINEL_DIR="$TMP_DIR/sentinel-dir"
mkdir -p "$SENTINEL_DIR"
printf 'DO_NOT_OVERWRITE' > "$SENTINEL_FILE"

for sym_case in frameworks license infoplist contents; do
    BAD_APP="$TMP_DIR/bad-sign-${sym_case}/DemoApp.app"
    mkdir -p "$(dirname "$BAD_APP")"
    ditto --noextattr --norsrc "$UNSIGNED_OUT" "$BAD_APP"
    case "$sym_case" in
        frameworks)
            rm -rf -- "$BAD_APP/Contents/Frameworks"
            ln -s "$SENTINEL_DIR" "$BAD_APP/Contents/Frameworks"
            ;;
        license)
            ln -s "$SENTINEL_FILE" "$BAD_APP/Contents/Resources/Sparkle-LICENSE.txt"
            ;;
        infoplist)
            rm -f -- "$BAD_APP/Contents/Info.plist"
            ln -s "$SENTINEL_FILE" "$BAD_APP/Contents/Info.plist"
            ;;
        contents)
            mv "$BAD_APP/Contents" "$TMP_DIR/bad-sign-${sym_case}/RealContents"
            ln -s "$TMP_DIR/bad-sign-${sym_case}/RealContents" "$BAD_APP/Contents"
            ;;
    esac
    if (
        cd "$BUILD_REPO" || exit 1
        PATH="$SIGN_SHIMS:$PATH" \
        SIGN_CALL_LOG="$SIGN_CALL_LOG" \
        MODA_OUTPUT_DIR="$TMP_DIR/signed-bad-${sym_case}" \
        MODA_SIGN_IDENTITY="Developer ID Application: Test" \
        bash "$SIGN_SCRIPT" --unsigned-app "$BAD_APP" --sparkle-dir "$FAKE_SPARKLE" --refresh-info-plist
    ) >/dev/null 2>&1; then
        fail "sign-and-package.sh accepted critical symlink case: $sym_case"
    fi
done
[[ "$(cat "$SENTINEL_FILE")" == "DO_NOT_OVERWRITE" ]] || fail "sentinel file was modified through symlink!"
pass "sign-and-package.sh refreshes Info.plist, cleans stale artifacts, and blocks critical-path symlinks"

# --- Test 6: static workflow & script security invariants ---
python3 - "$ROOT_DIR" <<'PY'
import glob, os, re, sys

root = sys.argv[1]

# 6a: All GitHub Actions uses: in .github/workflows/*.yml must be pinned to 40-char lowercase SHA
wf_files = sorted(glob.glob(os.path.join(root, ".github", "workflows", "*.yml")))
assert len(wf_files) == 4, f"expected 4 workflows, found {wf_files}"
for wf in wf_files:
    text = open(wf, encoding="utf-8").read()
    for lineno, line in enumerate(text.splitlines(), 1):
        m = re.match(r"^\s*(?:-\s*)?uses:\s*([^\s#]+)", line)
        if m:
            target = m.group(1).strip("'\"")
            assert re.search(r"@[0-9a-f]{40}$", target), f"{wf}:{lineno} unpinned action: {target}"

# 6b: macos-release.yml invariants (no product_index, 2 jobs, artifact output reuse, locked R2 API URL, RUNNER_TEMP signing)
rel_text = open(os.path.join(root, ".github", "workflows", "macos-release.yml"), encoding="utf-8").read()
for forbidden in ("product_index", "product-index", "product_id", "PRODUCT_INDEX", "update-product-index"):
    assert forbidden not in rel_text, f"macos-release.yml still contains {forbidden}"
assert "MODA_R2_UPLOAD_PROXY_URL: https://notify.modainnovation.com/internal/r2" in rel_text
assert "CLOUDFLARE_API_BASE_URL: https://api.cloudflare.com/client/v4" in rel_text
assert "MODA_R2_TEST_ALLOW_LOOPBACK_API: ''" in rel_text
assert "MODA_R2_UPLOAD_TOKEN: ${{ secrets.MODA_R2_UPLOAD_TOKEN }}" in rel_text
assert "MODA_SIGNING_DIR: ${{ runner.temp }}/moda-signing" in rel_text
assert 'MODA_SIGNING_DIR=$RUNNER_TEMP/moda-signing' in rel_text
assert ".build/signing" not in rel_text, "macos-release.yml must never place signing dir inside workspace"
assert "unsigned_app_artifact: ${{ steps.pack_unsigned.outputs.artifact_name }}" in rel_text
assert "name: ${{ needs.build.outputs.unsigned_app_artifact }}" in rel_text
assert "\n  build:\n" in rel_text and "\n  sign-and-publish:\n" in rel_text
build_section = rel_text.split("\n  build:\n", 1)[1].split("\n  sign-and-publish:\n", 1)[0]
assert "secrets." not in build_section and "secrets[" not in build_section, "build job must not access any secrets"
assert "\n    environment:" not in build_section, "build job must not bind release_environment"
sign_section = rel_text.split("\n  sign-and-publish:\n", 1)[1]
assert "./build.sh" not in sign_section, "sign-and-publish must never invoke caller ./build.sh"
assert "MODA_POST_BUNDLE_SCRIPT" not in sign_section, "sign-and-publish must never invoke post_bundle_script"
assert "MODA_TEST_COMMAND" not in sign_section, "sign-and-publish must never invoke test_command"

# 6b2: macos-release.yml explicit workflow_call.secrets & smooth fallback inputs
wf_call_block = rel_text.split("\njobs:\n", 1)[0]
assert "\n    secrets:\n" in wf_call_block, "macos-release.yml missing on.workflow_call.secrets"
secrets_block = wf_call_block.split("\n    secrets:\n", 1)[1]
for required_secret in (
    "APP_KEYCHAIN_BASE64",
    "APP_KEYCHAIN_PASSWORD",
    "SPARKLE_PRIVATE_KEY",
    "MODA_R2_UPLOAD_TOKEN",
):
    m = re.search(
        rf"^      {required_secret}:\n(?:        [^\n]+\n)*?        required:\s*false\s*$",
        secrets_block,
        re.MULTILINE,
    )
    assert m, f"macos-release.yml must explicitly declare {required_secret} (required: false)"

inputs_block = wf_call_block.split("\n    inputs:\n", 1)[1].split("\n    secrets:\n", 1)[0]
for legacy_input in ("keychain_base64_secret", "keychain_password_secret"):
    m = re.search(
        rf"^      {legacy_input}:\n((?:        [^\n]+\n)+)",
        inputs_block,
        re.MULTILINE,
    )
    assert m, f"macos-release.yml missing {legacy_input} input"
    body = m.group(1)
    assert re.search(r"^\s+required:\s*false\s*$", body, re.MULTILINE), f"{legacy_input} must be required: false"
    assert re.search(r"^\s+default:\s*''\s*$", body, re.MULTILINE), f"{legacy_input} must default to empty string"

assert "KEYCHAIN_BASE64: ${{ secrets.APP_KEYCHAIN_BASE64 || (inputs.keychain_base64_secret != '' && secrets[inputs.keychain_base64_secret]) || secrets.KEYCHAIN_BASE64 }}" in sign_section
assert "KEYCHAIN_PASSWORD: ${{ secrets.APP_KEYCHAIN_PASSWORD || (inputs.keychain_password_secret != '' && secrets[inputs.keychain_password_secret]) || secrets.KEYCHAIN_PASSWORD }}" in sign_section
assert "SPARKLE_KEY: ${{ (inputs.sparkle_private_key_secret != '' && secrets[inputs.sparkle_private_key_secret]) || secrets.SPARKLE_PRIVATE_KEY || '' }}" in sign_section

# macos-ci.yml and macos-verify-distribution.yml must not require any secrets
for no_secret_wf in ("macos-ci.yml", "macos-verify-distribution.yml"):
    t = open(os.path.join(root, ".github", "workflows", no_secret_wf), encoding="utf-8").read()
    assert "\n    secrets:" not in t, f"{no_secret_wf} should not declare workflow_call.secrets"
    assert "secrets." not in t and "secrets[" not in t, f"{no_secret_wf} should not reference secrets"

# README.md must document Environment isolation mode, explicit secrets, and locked proxy URL
readme_text = open(os.path.join(root, "README.md"), encoding="utf-8").read()
for doc_token in (
    "macos-release",
    "APP_KEYCHAIN_BASE64",
    "APP_KEYCHAIN_PASSWORD",
    "SPARKLE_PRIVATE_KEY",
    "MODA_R2_UPLOAD_TOKEN",
    "https://notify.modainnovation.com/internal/r2",
):
    assert doc_token in readme_text, f"README.md missing documentation for {doc_token}"

# upload-r2-release.sh static checks: umask 077, 0600 header file, no inline Authorization header on curl CLI
upload_text = open(os.path.join(root, "scripts", "macos", "upload-r2-release.sh"), encoding="utf-8").read()
assert "umask 077" in upload_text
assert 'chmod 600 "$auth_header_file"' in upload_text
assert '-H @"$auth_header_file"' in upload_text
assert 'Authorization: Bearer' not in "\n".join(
    line for line in upload_text.splitlines() if "-H " in line
), "upload-r2-release.sh must never pass Authorization header directly on curl command line"
assert "curl_proto_args=(--proto '=https' --proto-redir '=https')" in upload_text

# 6c: [L2] All reusable workflows validate exact ModaInnovation/.github/.github/workflows/<file>@${INFRA_REF} and strict workflow_sha
for name in ("macos-ci.yml", "macos-release.yml", "macos-verify-distribution.yml"):
    t = open(os.path.join(root, ".github", "workflows", name), encoding="utf-8").read()
    assert "^[0-9a-f]{40}$" in t, f"{name} missing 40-char SHA check for infra_ref"
    expected_ref = f'ModaInnovation/.github/.github/workflows/{name}@${{INFRA_REF}}'
    assert expected_ref in t, f"{name} missing exact workflow_ref check: {expected_ref}"
    assert 'if [[ "$CALLABLE_WORKFLOW_SHA" != "$INFRA_REF" ]]; then' in t, f"{name} missing strict workflow_sha equality check"

# 6d: [M2] ci.yml must run shellcheck unconditionally on ubuntu-latest lint job
ci_text = open(os.path.join(root, ".github", "workflows", "ci.yml"), encoding="utf-8").read()
assert "ubuntu-latest" in ci_text, "ci.yml missing ubuntu-latest lint job"
assert "shellcheck -x -P scripts/macos scripts/macos/*.sh tests/*.sh" in ci_text
assert "if command -v shellcheck" not in ci_text, "ci.yml must not silently skip shellcheck"

# 6e: Every curl -L / --location in scripts/macos/*.sh must enforce --proto '=https' and --proto-redir '=https'
for sh in sorted(glob.glob(os.path.join(root, "scripts", "macos", "*.sh"))):
    lines = open(sh, encoding="utf-8").read().splitlines()
    for i, line in enumerate(lines):
        if "curl " in line and ("-L" in line or "--location" in line or "-fsSL" in line or "-sSL" in line):
            stmt = line
            j = i
            while stmt.rstrip().endswith("\\") and j + 1 < len(lines):
                j += 1
                stmt += " " + lines[j]
            assert "--proto '=https'" in stmt, f"{sh}:{i+1} curl missing --proto '=https'"
            assert "--proto-redir '=https'" in stmt, f"{sh}:{i+1} curl missing --proto-redir '=https'"
PY
pass "static security invariants verified across workflows and scripts"

echo "ALL HARDENING TESTS PASSED"
