#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
UPLOAD_SCRIPT="$ROOT_DIR/scripts/macos/upload-r2-release.sh"
VERIFY_SCRIPT="$ROOT_DIR/scripts/macos/verify-distribution.sh"

TMP_DIR=$(mktemp -d)
trap 'rm -rf -- "$TMP_DIR"' EXIT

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

# --- Fixtures ---
RELEASE_DIR="$TMP_DIR/release"
mkdir -p "$RELEASE_DIR"
DMG="$RELEASE_DIR/modaBar-0.17.1-arm64.dmg"
printf 'fake-dmg-payload-for-modabar-0.17.1-binary' > "$DMG"
DMG_SHA=$(sha256_of "$DMG")
DMG_SIZE=$(file_size "$DMG")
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
      <enclosure url="https://github.com/ModaInnovation/modabar/releases/download/v0.17.1/modaBar-0.17.1-arm64.dmg" length="${DMG_SIZE}" type="application/octet-stream" sparkle:edSignature="EDSIG_V0171_ABC123=="/>
    </item>
  </channel>
</rss>
EOF
ORIG_APPCAST_SHA=$(sha256_of "$APPCAST")

# --- Test 1: dry-run generates .sha256, latest.json, rewrites appcast.xml without mutating original ---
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
    "EDSIG_V0171_ABC123==" "preserved sparkle:edSignature"
assert_eq "$(xmllint --nonet --xpath 'string(/rss/channel/item[1]/enclosure/@length)' "$STAGING_1/appcast.xml")" \
    "$DMG_SIZE" "preserved enclosure length"

# Verify dry-run prints strict order: dmg -> sha256 -> appcast -> latest
ORDER=$(printf '%s\n' "$DRY_OUT" | sed -n 's|^\[dry-run\] #[0-9]* PUT .*/objects/\([^ ]*\).*|\1|p' | paste -sd ',' -)
assert_eq "$ORDER" \
    "modabar/v0.17.1/modaBar-0.17.1-arm64.dmg,modabar/v0.17.1/modaBar-0.17.1-arm64.dmg.sha256,modabar/appcast.xml,modabar/latest.json" \
    "dry-run upload order"
pass "dry-run generates sha256, latest.json, rewrites appcast.xml and preserves EdDSA signature"

# --- Test 2: multi-item appcast only rewrites matching version ---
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
pass "multi-item appcast rewrites only target version"

# --- Test 3: existing .sha256 reused; mismatched .sha256 rejected ---
CUSTOM_SHA_DIR="$TMP_DIR/custom-sha"
mkdir -p "$CUSTOM_SHA_DIR"
cp "$DMG" "$CUSTOM_SHA_DIR/modaBar-0.17.1-arm64.dmg"
printf '%s  modaBar-0.17.1-arm64.dmg\n' "$DMG_SHA" > "$CUSTOM_SHA_DIR/modaBar-0.17.1-arm64.dmg.sha256"
bash "$UPLOAD_SCRIPT" --slug modabar --tag v0.17.1 --dmg "$CUSTOM_SHA_DIR/modaBar-0.17.1-arm64.dmg" --dry-run >/dev/null
printf '%s  modaBar-0.17.1-arm64.dmg\n' "0000000000000000000000000000000000000000000000000000000000000000" > "$CUSTOM_SHA_DIR/modaBar-0.17.1-arm64.dmg.sha256"
if bash "$UPLOAD_SCRIPT" --slug modabar --tag v0.17.1 --dmg "$CUSTOM_SHA_DIR/modaBar-0.17.1-arm64.dmg" --dry-run >/dev/null 2>&1; then
    fail "expected mismatched .sha256 to fail"
fi
pass "existing .sha256 validated and mismatch rejected"

# --- Test 4: real HTTP upload against mock R2 REST API (order, raw slashes, encoding, headers, fallback token, HEAD fallback) ---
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
import hashlib, json, sys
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
        if mode == "fail_dmg" and self.path.endswith(".dmg"):
            payload = json.dumps({"success": False, "errors": [{"code": 500, "message": "boom"}]}).encode()
            self.send_response(500)
            self.send_header("Content-Type", "application/json")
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
        if self.path not in stored_sizes:
            self.send_response(404)
            self.end_headers()
            return
        self.send_response(200)
        self.send_header("Content-Length", str(stored_sizes[self.path]))
        self.send_header("ETag", '"head-verified"')
        self.end_headers()

server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
with open(port_path, "w", encoding="utf-8") as fh:
    fh.write(str(server.server_address[1]))
server.serve_forever()
PY
MOCK_PID=$!
cleanup() {
    kill "$MOCK_PID" 2>/dev/null || true
    wait "$MOCK_PID" 2>/dev/null || true
    rm -rf -- "$TMP_DIR"
}
trap cleanup EXIT

for _ in $(seq 1 50); do
    [[ -s "$PORT_FILE" ]] && break
    sleep 0.05
done
MOCK_PORT=$(cat "$PORT_FILE")
MOCK_API="http://127.0.0.1:${MOCK_PORT}/client/v4"

# 4a: normal upload with special chars + CLOUDFLARE_API_TOKEN fallback + custom public base url trailing slash
: > "$LOG_FILE"
CLOUDFLARE_ACCOUNT_ID="acct123" \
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

python3 - "$LOG_FILE" "$SPECIAL_DMG_SHA" <<'PY'
import json, sys

with open(sys.argv[1], encoding="utf-8") as fh:
    reqs = [json.loads(line) for line in fh if line.strip()]
dmg_sha = sys.argv[2]

assert len(reqs) == 4, f"expected 4 PUT requests, got {len(reqs)}: {reqs}"
expected = [
    ("/client/v4/accounts/acct123/r2/buckets/moda-releases/objects/modabar/v0.17.1/modaBar%200.17.1%2Btest.dmg", "application/x-apple-diskimage", "public, max-age=31536000, immutable"),
    ("/client/v4/accounts/acct123/r2/buckets/moda-releases/objects/modabar/v0.17.1/modaBar%200.17.1%2Btest.dmg.sha256", "text/plain; charset=utf-8", "public, max-age=31536000, immutable"),
    ("/client/v4/accounts/acct123/r2/buckets/moda-releases/objects/modabar/appcast.xml", "application/xml; charset=utf-8", "public, max-age=60, stale-while-revalidate=300"),
    ("/client/v4/accounts/acct123/r2/buckets/moda-releases/objects/modabar/latest.json", "application/json; charset=utf-8", "public, max-age=60, stale-while-revalidate=300"),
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

# 4b: HEAD verification fallback when PUT omits ETag and size
: > "$LOG_FILE"
printf 'head_fallback' > "$MOCK_MODE_FILE"
CLOUDFLARE_ACCOUNT_ID="acct123" \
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

# 4c: atomicity — when PUT returns success:false, stops before uploading pointers
: > "$LOG_FILE"
printf 'success_false' > "$MOCK_MODE_FILE"
if CLOUDFLARE_ACCOUNT_ID="acct123" CLOUDFLARE_R2_API_TOKEN="tok_r2" \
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

# --- Test 5: no appcast.xml cleanly skips appcast ---
NO_APPCAST_DIR="$TMP_DIR/no-appcast"
mkdir -p "$NO_APPCAST_DIR"
cp "$DMG" "$NO_APPCAST_DIR/modaBar-0.17.1-arm64.dmg"
NO_APPCAST_OUT=$(bash "$UPLOAD_SCRIPT" --slug modabar --tag v0.17.1 --dmg "$NO_APPCAST_DIR/modaBar-0.17.1-arm64.dmg" --dry-run)
if printf '%s' "$NO_APPCAST_OUT" | grep -q 'objects/modabar/appcast.xml'; then
    fail "should not plan appcast.xml upload when absent"
fi
ORDER_NO_APPCAST=$(printf '%s\n' "$NO_APPCAST_OUT" | sed -n 's|^\[dry-run\] #[0-9]* PUT .*/objects/\([^ ]*\).*|\1|p' | paste -sd ',' -)
assert_eq "$ORDER_NO_APPCAST" \
    "modabar/v0.17.1/modaBar-0.17.1-arm64.dmg,modabar/v0.17.1/modaBar-0.17.1-arm64.dmg.sha256,modabar/latest.json" \
    "order without appcast"
pass "missing appcast.xml is skipped cleanly"

# --- Test 6: verify-distribution.sh redirect & enclosure compatibility ---
VERIFY_REPO="$TMP_DIR/verify-repo"
mkdir -p "$VERIFY_REPO/Resources" "$TMP_DIR/shims"
cat > "$VERIFY_REPO/Resources/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>modaBar</string>
  <key>CFBundleIdentifier</key><string>com.modainnovation.modabar</string>
  <key>SUFeedURL</key><string>https://github.com/ModaInnovation/modabar/releases/latest/download/appcast.xml</string>
</dict>
</plist>
EOF

VERIFY_APPCAST_GH="$TMP_DIR/verify-appcast-gh.xml"
VERIFY_APPCAST_R2="$TMP_DIR/verify-appcast-r2.xml"
VERIFY_APPCAST_BAD="$TMP_DIR/verify-appcast-bad.xml"
cp "$APPCAST" "$VERIFY_APPCAST_GH"
cp "$STAGING_1/appcast.xml" "$VERIFY_APPCAST_R2"
sed 's|https://github.com/ModaInnovation/modabar/releases/download/v0.17.1/modaBar-0.17.1-arm64.dmg|https://evil.example.com/modaBar-0.17.1-arm64.dmg|' "$APPCAST" > "$VERIFY_APPCAST_BAD"

cat > "$TMP_DIR/shims/gh" <<'SHIM'
#!/bin/bash
appcast_sha=$(shasum -a 256 "$MOCK_APPCAST_FILE" | cut -d' ' -f1)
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
    *appcast.xml)
        cp "$MOCK_APPCAST_FILE" "$out"
        printf '%s' "$url"
        ;;
    https://modainnovation.com/modabar/download)
        cp "$MOCK_DMG_FILE" "$out"
        printf '%s' "$MOCK_REDIRECT_TARGET"
        ;;
    https://dl.modainnovation.com/*|https://github.com/*|https://release-assets.githubusercontent.com/*)
        cp "$MOCK_DMG_FILE" "$out"
        printf '%s' "$url"
        ;;
    *)
        cp "$MOCK_DMG_FILE" "$out"
        printf '%s' "$url"
        ;;
esac
SHIM
chmod +x "$TMP_DIR/shims/curl"

run_verify() {
    local appcast_file=$1 redirect_target=$2
    (
        cd "$VERIFY_REPO"
        PATH="$TMP_DIR/shims:$PATH" \
        GH_REPO="ModaInnovation/modabar" \
        MOCK_APPCAST_FILE="$appcast_file" \
        MOCK_DMG_FILE="$DMG" \
        MOCK_REDIRECT_TARGET="$redirect_target" \
        MODA_EXTRA_DOWNLOAD_URLS="https://modainnovation.com/modabar/download" \
        bash "$VERIFY_SCRIPT" v0.17.1
    )
}

run_verify "$VERIFY_APPCAST_GH" "https://release-assets.githubusercontent.com/github-production-release-asset/123/modaBar-0.17.1-arm64.dmg" >/dev/null
pass "verify-distribution accepts GitHub appcast + GitHub Releases redirect"

run_verify "$VERIFY_APPCAST_GH" "https://dl.modainnovation.com/modabar/v0.17.1/modaBar-0.17.1-arm64.dmg" >/dev/null
pass "verify-distribution accepts GitHub appcast + R2 redirect"

run_verify "$VERIFY_APPCAST_R2" "https://dl.modainnovation.com/modabar/v0.17.1/modaBar-0.17.1-arm64.dmg" >/dev/null
pass "verify-distribution accepts R2 enclosure URL + R2 redirect"

if run_verify "$VERIFY_APPCAST_GH" "https://evil.example.com/modaBar-0.17.1-arm64.dmg" >/dev/null 2>&1; then
    fail "verify-distribution should reject redirect to untrusted domain"
fi
pass "verify-distribution rejects redirect to untrusted domain"

if run_verify "$VERIFY_APPCAST_BAD" "https://dl.modainnovation.com/modabar/v0.17.1/modaBar-0.17.1-arm64.dmg" >/dev/null 2>&1; then
    fail "verify-distribution should reject unexpected appcast enclosure URL"
fi
pass "verify-distribution rejects unexpected appcast enclosure URL"

echo "ALL TESTS PASSED"
