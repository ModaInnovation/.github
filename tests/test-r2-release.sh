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
    "EDSIG_V0171_ABC123==" "preserved sparkle:edSignature"
assert_eq "$(xmllint --nonet --xpath 'string(/rss/channel/item[1]/enclosure/@length)' "$STAGING_1/appcast.xml")" \
    "$DMG_SIZE" "preserved enclosure length"

ORDER=$(printf '%s\n' "$DRY_OUT" | sed -n 's|^\[dry-run\] #[0-9]* PUT .*/objects/\([^ ]*\).*|\1|p' | paste -sd ',' -)
assert_eq "$ORDER" \
    "modabar/v0.17.1/modaBar-0.17.1-arm64.dmg,modabar/v0.17.1/modaBar-0.17.1-arm64.dmg.sha256,modabar/appcast.xml,modabar/latest.json" \
    "dry-run upload order"
pass "dry-run generates sha256, latest.json, rewrites unsigned appcast.xml and preserves EdDSA signature"

# --- Test 2: [B1] pre-signed appcast-r2.xml preserved byte-for-byte; rewriting signed feed rejected ---
SIGNED_R2_APPCAST="$TMP_DIR/appcast-r2-signed.xml"
cat > "$SIGNED_R2_APPCAST" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<!-- sparkle:edSignature="FEED_SIG_R2_FULL==" -->
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" sparkle:edSignature="FEED_SIG_R2_FULL==">
  <channel>
    <title>modaBar</title>
    <sparkle:bundleIdentifier>com.modainnovation.modabar</sparkle:bundleIdentifier>
    <item>
      <title>modaBar 0.17.1</title>
      <sparkle:version>42</sparkle:version>
      <sparkle:shortVersionString>0.17.1</sparkle:shortVersionString>
      <enclosure url="https://dl.modainnovation.com/modabar/v0.17.1/modaBar-0.17.1-arm64.dmg" length="${DMG_SIZE}" type="application/octet-stream" sparkle:edSignature="DMG_SIG=="/>
    </item>
  </channel>
</rss>
EOF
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
            printf '<!-- sparkle:edSignature="FEED_SIG_COMMENT==" -->\n' > "$SIGNED_GH"
            cat "$APPCAST" >> "$SIGNED_GH"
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

# --- Test 4: input validation (sha256 mismatch, account id, newline token, dotted bucket, tag='.') ---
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
pass "input validations reject mismatched sha256, dotted bucket, tag='.', bad account id, and newline token"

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

for _ in $(seq 1 50); do
    [[ -s "$PORT_FILE" ]] && break
    sleep 0.05
done
MOCK_PORT=$(cat "$PORT_FILE")
MOCK_API="http://127.0.0.1:${MOCK_PORT}/client/v4"

# 5a: normal upload with special chars + CLOUDFLARE_API_TOKEN fallback + trailing slash
: > "$LOG_FILE"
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
if CLOUDFLARE_ACCOUNT_ID="$ACCOUNT_ID" CLOUDFLARE_R2_API_TOKEN="tok_r2" \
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
if CLOUDFLARE_ACCOUNT_ID="$ACCOUNT_ID" CLOUDFLARE_R2_API_TOKEN="tok_r2" \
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

# --- Test 6: no appcast.xml cleanly skips appcast ---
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

# --- Test 7: [M1 & M2] verify-distribution.sh strict URL allowlist and distinct GitHub vs R2 appcast ---
VERIFY_GH_REPO="$TMP_DIR/verify-gh-repo"
VERIFY_R2_REPO="$TMP_DIR/verify-r2-repo"
mkdir -p "$VERIFY_GH_REPO/Resources" "$VERIFY_R2_REPO/Resources" "$TMP_DIR/shims"

write_plist() {
    local dest=$1 feed_url=$2
    cat > "$dest" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>modaBar</string>
  <key>CFBundleIdentifier</key><string>com.modainnovation.modabar</string>
  <key>SUFeedURL</key><string>${feed_url}</string>
</dict>
</plist>
EOF
}

write_plist "$VERIFY_GH_REPO/Resources/Info.plist" "https://github.com/ModaInnovation/modabar/releases/latest/download/appcast.xml"
write_plist "$VERIFY_R2_REPO/Resources/Info.plist" "https://dl.modainnovation.com/modabar/appcast.xml"

VERIFY_APPCAST_GH="$TMP_DIR/verify-appcast-gh.xml"
VERIFY_APPCAST_R2="$TMP_DIR/verify-appcast-r2.xml"
VERIFY_APPCAST_BAD_URL="$TMP_DIR/verify-appcast-bad-url.xml"
VERIFY_APPCAST_BAD_LEN="$TMP_DIR/verify-appcast-bad-len.xml"
cp "$APPCAST" "$VERIFY_APPCAST_GH"
cp "$SIGNED_R2_APPCAST" "$VERIFY_APPCAST_R2"
[[ "$(sha256_of "$VERIFY_APPCAST_GH")" != "$(sha256_of "$VERIFY_APPCAST_R2")" ]] \
    || fail "test fixture requires distinct GH and R2 appcast digests"
sed 's|https://github.com/ModaInnovation/modabar/releases/download/v0.17.1/modaBar-0.17.1-arm64.dmg|https://evil.example.com/modaBar-0.17.1-arm64.dmg|' "$APPCAST" > "$VERIFY_APPCAST_BAD_URL"
sed "s|length=\"${DMG_SIZE}\"|length=\"999999\"|" "$SIGNED_R2_APPCAST" > "$VERIFY_APPCAST_BAD_LEN"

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
    https://dl.modainnovation.com/*appcast.xml)
        cp "$MOCK_R2_APPCAST_FILE" "$out"
        printf '%s' "$url"
        ;;
    https://modainnovation.com/modabar/download)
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
    local repo_dir=$1 gh_appcast=$2 r2_appcast=$3 redirect_target=$4
    (
        cd "$repo_dir"
        PATH="$TMP_DIR/shims:$PATH" \
        GH_REPO="ModaInnovation/modabar" \
        MOCK_GH_APPCAST_FILE="$gh_appcast" \
        MOCK_R2_APPCAST_FILE="$r2_appcast" \
        MOCK_DMG_FILE="$DMG" \
        MOCK_REDIRECT_TARGET="$redirect_target" \
        MODA_EXTRA_DOWNLOAD_URLS="https://modainnovation.com/modabar/download" \
        bash "$VERIFY_SCRIPT" v0.17.1
    )
}

run_verify "$VERIFY_GH_REPO" "$VERIFY_APPCAST_GH" "$VERIFY_APPCAST_R2" \
    "https://release-assets.githubusercontent.com/github-production-release-asset/123/modaBar-0.17.1-arm64.dmg" >/dev/null
pass "verify-distribution accepts GitHub appcast + GitHub Releases redirect"

run_verify "$VERIFY_GH_REPO" "$VERIFY_APPCAST_GH" "$VERIFY_APPCAST_R2" \
    "https://dl.modainnovation.com/modabar/v0.17.1/modaBar-0.17.1-arm64.dmg" >/dev/null
pass "verify-distribution accepts GitHub appcast + R2 redirect"

run_verify "$VERIFY_R2_REPO" "$VERIFY_APPCAST_GH" "$VERIFY_APPCAST_R2" \
    "https://dl.modainnovation.com/modabar/v0.17.1/modaBar-0.17.1-arm64.dmg" >/dev/null
pass "verify-distribution accepts R2 SUFeedURL with distinct appcast SHA-256 + matching DMG"

if run_verify "$VERIFY_R2_REPO" "$VERIFY_APPCAST_GH" "$VERIFY_APPCAST_BAD_LEN" \
    "https://dl.modainnovation.com/modabar/v0.17.1/modaBar-0.17.1-arm64.dmg" >/dev/null 2>&1; then
    fail "verify-distribution should reject R2 appcast with mismatched enclosure length"
fi
pass "verify-distribution rejects R2 appcast with mismatched enclosure length"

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
