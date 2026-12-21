#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
LIB_SCRIPT="$ROOT_DIR/scripts/macos/lib.sh"
PREPARE_SIGNING="$ROOT_DIR/scripts/macos/prepare-signing.sh"
UNPACK_SCRIPT="$ROOT_DIR/scripts/macos/unpack-unsigned-app.sh"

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
    local dest=$1 app_name=$2 bundle_id=$3
    cat > "$dest" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>${app_name}</string>
  <key>CFBundleIdentifier</key><string>${bundle_id}</string>
  <key>CFBundleShortVersionString</key><string>1.0.0</string>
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

# --- Test 2: prepare-signing.sh refuses GITHUB_WORKSPACE signing dir under GITHUB_ACTIONS=true ---
write_plist "$LIB_REPO/Resources/Info.plist" "modaBar" "com.modainnovation.modabar"
if (
    cd "$LIB_REPO" || exit 1
    GITHUB_ACTIONS=true \
    GITHUB_WORKSPACE="$LIB_REPO" \
    RUNNER_TEMP="$TMP_DIR/runner-temp" \
    MODA_SIGNING_DIR="$LIB_REPO/.build/signing" \
    KEYCHAIN_BASE64="dGVzdA==" \
    KEYCHAIN_PASSWORD="pw" \
    SPARKLE_KEY="key" \
    SIGNING_CERT_SHA256="0000000000000000000000000000000000000000000000000000000000000000" \
    bash "$PREPARE_SIGNING"
) >/dev/null 2>&1; then
    fail "prepare-signing.sh should reject MODA_SIGNING_DIR inside GITHUB_WORKSPACE"
fi
pass "prepare-signing.sh blocks signing dir inside GITHUB_WORKSPACE in CI"

# --- Test 3: unpack-unsigned-app.sh verifies SHA-256 and blocks tar traversal / symlink escapes ---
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

if bash "$UNPACK_SCRIPT" --archive "$VALID_TAR" --sha256 "0000000000000000000000000000000000000000000000000000000000000000" --dest "$TMP_DIR/unpacked-bad-sha" --app-name "TestApp" >/dev/null 2>&1; then
    fail "unpack-unsigned-app.sh accepted mismatched SHA-256"
fi

# Generate malicious tarballs: path traversal, out-of-bundle file, escaping symlink, absolute path
python3 - "$TMP_DIR" <<'PY'
import io, os, sys, tarfile

tmp = sys.argv[1]

def make_tar(filename, entries):
    path = os.path.join(tmp, filename)
    with tarfile.open(path, "w:gz") as tf:
        for name, kind, payload in entries:
            ti = tarfile.TarInfo(name=name)
            if kind == "file":
                ti.size = len(payload)
                ti.mode = 0o755
                tf.addfile(ti, io.BytesIO(payload))
            elif kind == "sym":
                ti.type = tarfile.SYMTYPE
                ti.linkname = payload
                tf.addfile(ti)

make_tar("evil-traversal.tar.gz", [
    ("TestApp.app/Contents/MacOS/TestApp", "file", b"bin"),
    ("TestApp.app/Contents/../../evil.txt", "file", b"pwn"),
])
make_tar("evil-abs.tar.gz", [
    ("TestApp.app/Contents/MacOS/TestApp", "file", b"bin"),
    ("/tmp/evil.txt", "file", b"pwn"),
])
make_tar("evil-outside.tar.gz", [
    ("TestApp.app/Contents/MacOS/TestApp", "file", b"bin"),
    ("Other.app/evil.txt", "file", b"pwn"),
])
make_tar("evil-symlink.tar.gz", [
    ("TestApp.app/Contents/MacOS/TestApp", "file", b"bin"),
    ("TestApp.app/Contents/Resources/escape", "sym", "../../../etc/passwd"),
])
PY

for evil in evil-traversal.tar.gz evil-abs.tar.gz evil-outside.tar.gz evil-symlink.tar.gz; do
    evil_sha=$(shasum -a 256 "$TMP_DIR/$evil" | awk '{print tolower($1)}')
    if bash "$UNPACK_SCRIPT" --archive "$TMP_DIR/$evil" --sha256 "$evil_sha" --dest "$TMP_DIR/unpacked-$evil" --app-name "TestApp" >/dev/null 2>&1; then
        fail "unpack-unsigned-app.sh accepted malicious archive: $evil"
    fi
done
pass "unpack-unsigned-app.sh verifies SHA-256 and blocks traversal, absolute, outside, and escaping-symlink archives"

# --- Test 4: build.sh --unsigned, copy_resource() traversal/symlink blocking, and globbing safety ---
BUILD_REPO="$TMP_DIR/build-repo"
mkdir -p "$BUILD_REPO/Resources/en.lproj" "$BUILD_REPO/fake-bin" "$TMP_DIR/outside"
printf 'secret' > "$TMP_DIR/outside/leak.txt"
printf 'ok' > "$BUILD_REPO/Resources/good.txt"
printf '"k" = "v";\n' > "$BUILD_REPO/Resources/en.lproj/Localizable.strings"
ln -s "$TMP_DIR/outside/leak.txt" "$BUILD_REPO/Resources/symlink-leak.txt"
write_plist "$BUILD_REPO/Resources/Info.plist" "DemoApp" "com.modainnovation.demoapp"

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

# Shim sparkle.sh via local fake scripts dir? No, use a minimal wrapper copy of scripts/macos with fake sparkle.sh
MOCK_SCRIPTS="$TMP_DIR/mock-scripts"
cp -R "$ROOT_DIR/scripts/macos" "$MOCK_SCRIPTS"
cat > "$MOCK_SCRIPTS/sparkle.sh" <<'EOF'
#!/bin/bash
d=$(mktemp -d)
mkdir -p "$d/Sparkle.framework" "$d/bin"
printf 'MIT' > "$d/LICENSE"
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

# --- Test 5: static workflow & script security invariants ---
python3 - "$ROOT_DIR" <<'PY'
import glob, os, re, sys

root = sys.argv[1]

# 5a: All GitHub Actions uses: in .github/workflows/*.yml must be pinned to 40-char lowercase SHA
wf_files = sorted(glob.glob(os.path.join(root, ".github", "workflows", "*.yml")))
assert len(wf_files) == 4, f"expected 4 workflows, found {wf_files}"
for wf in wf_files:
    text = open(wf, encoding="utf-8").read()
    for lineno, line in enumerate(text.splitlines(), 1):
        m = re.match(r"^\s*(?:-\s*)?uses:\s*([^\s#]+)", line)
        if m:
            target = m.group(1).strip("'\"")
            assert re.search(r"@[0-9a-f]{40}$", target), f"{wf}:{lineno} unpinned action: {target}"

# 5b: macos-release.yml must have no product_index references, two jobs (build & sign-and-publish),
# locked CLOUDFLARE_API_BASE_URL, RUNNER_TEMP signing dir, and no ./build.sh in sign-and-publish
rel_text = open(os.path.join(root, ".github", "workflows", "macos-release.yml"), encoding="utf-8").read()
for forbidden in ("product_index", "product-index", "product_id", "PRODUCT_INDEX", "update-product-index"):
    assert forbidden not in rel_text, f"macos-release.yml still contains {forbidden}"
assert "CLOUDFLARE_API_BASE_URL: https://api.cloudflare.com/client/v4" in rel_text
assert "MODA_SIGNING_DIR: ${{ runner.temp }}/moda-signing" in rel_text
assert 'MODA_SIGNING_DIR=$RUNNER_TEMP/moda-signing' in rel_text
assert ".build/signing" not in rel_text, "macos-release.yml must never place signing dir inside workspace"
assert "\n  build:\n" in rel_text and "\n  sign-and-publish:\n" in rel_text
sign_section = rel_text.split("\n  sign-and-publish:\n", 1)[1]
assert "./build.sh" not in sign_section, "sign-and-publish must never invoke caller ./build.sh"
assert "MODA_POST_BUNDLE_SCRIPT" not in sign_section, "sign-and-publish must never invoke post_bundle_script"
assert "MODA_TEST_COMMAND" not in sign_section, "sign-and-publish must never invoke test_command"

# 5c: All reusable workflows validate inputs.infra_ref format and workflow_ref suffix
for name in ("macos-ci.yml", "macos-release.yml", "macos-verify-distribution.yml"):
    t = open(os.path.join(root, ".github", "workflows", name), encoding="utf-8").read()
    assert "^[0-9a-f]{40}$" in t, f"{name} missing 40-char SHA check for infra_ref"
    assert "workflow_ref" in t, f"{name} missing workflow_ref suffix check"

# 5d: Every curl -L / --location in scripts/macos/*.sh must enforce --proto '=https' and --proto-redir '=https'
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
