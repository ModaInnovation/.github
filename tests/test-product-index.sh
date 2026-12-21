#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
UPDATE_SCRIPT="$ROOT_DIR/scripts/macos/update-product-index.sh"
TOOL_SRC="$ROOT_DIR/scripts/macos/product-index-tool.swift"

TMP_DIR=$(mktemp -d)
cleanup() {
    if [[ -n "${MOCK_PID:-}" ]]; then kill "$MOCK_PID" 2>/dev/null || true; wait "$MOCK_PID" 2>/dev/null || true; fi
    rm -rf -- "$TMP_DIR"
}
trap cleanup EXIT

pass() { printf 'PASS: %s\n' "$1"; }
fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }
assert_eq() { [[ "$1" == "$2" ]] || fail "$3 (expected=[$2], actual=[$1])"; }
sha256_of() { shasum -a 256 "$1" | awk '{print tolower($1)}'; }
file_size() { stat -f %z "$1" 2>/dev/null || stat -c %s "$1"; }

TOOL_BIN="$TMP_DIR/product-index-tool"
swiftc -parse-as-library "$TOOL_SRC" -o "$TOOL_BIN"
ACCOUNT_ID="0123456789abcdef0123456789abcdef"
PROD_PUB_B64="nsUxYvOOZ/rQw3nrmCgT54EyyT3JmPk4//MzsrZCENc="

# 1. Verify real production ModaKit signed product-index.json (public data only)
LIVE_FIXTURE="$TMP_DIR/live-product-index.json"
cat > "$LIVE_FIXTURE" <<'EOF'
{
  "keyId" : "moda-hub-v1",
  "payload" : "eyJlbnRpdGxlbWVudHMiOltdLCJnZW5lcmF0ZWRBdCI6IjIwMjYtMTItMjFUMDA6NTc6NTNaIiwicHJvZHVjdHMiOlt7ImF2YWlsYWJpbGl0eSI6ImF2YWlsYWJsZSIsImJ1bmRsZUlkIjoiY29tLm1vZGFpbm5vdmF0aW9uLm1vZGFwYXN0ZSIsImRpc3BsYXlOYW1lIjoibW9kYVBhc3RlIiwibWluaW11bU1hY09TIjoiMTUuMCIsInByb2R1Y3RJZCI6Im1vZGEucGFzdGUiLCJyZWxlYXNlQ2hhbm5lbCI6InN0YWJsZSIsInNjaGVtYVZlcnNpb24iOiIxLjAiLCJzdW1tYXJ5IjoiQ2xpcGJvYXJkIGhpc3RvcnkgZm9yIE1hYyIsInN1cHBvcnRlZEFyY2hpdGVjdHVyZXMiOlsiYXJtNjQiXSwid2Vic2l0ZVVSTCI6Imh0dHBzOlwvXC9tb2RhaW5ub3ZhdGlvbi5jb21cL21vZGFwYXN0ZSJ9LHsiYXZhaWxhYmlsaXR5IjoiYXZhaWxhYmxlIiwiYnVuZGxlSWQiOiJjb20ubW9kYXNob3QuY2FwdHVyZSIsImRpc3BsYXlOYW1lIjoibW9kYVNob3QiLCJtaW5pbXVtTWFjT1MiOiIxNS4wIiwicHJvZHVjdElkIjoibW9kYS5zaG90IiwicmVsZWFzZUNoYW5uZWwiOiJzdGFibGUiLCJzY2hlbWFWZXJzaW9uIjoiMS4wIiwic3VtbWFyeSI6IlNjcmVlbiBjYXB0dXJlIGFuZCByZWNvcmRpbmcgZm9yIE1hYyIsInN1cHBvcnRlZEFyY2hpdGVjdHVyZXMiOlsiYXJtNjQiXSwid2Vic2l0ZVVSTCI6Imh0dHBzOlwvXC9tb2RhaW5ub3ZhdGlvbi5jb21cL21vZGFzaG90In0seyJhdmFpbGFiaWxpdHkiOiJhdmFpbGFibGUiLCJidW5kbGVJZCI6ImNvbS5tb2RhaW5ub3ZhdGlvbi5tb2RhdGlsZSIsImRpc3BsYXlOYW1lIjoibW9kYVRpbGUiLCJtaW5pbXVtTWFjT1MiOiIxNS4wIiwicHJvZHVjdElkIjoibW9kYS50aWxlIiwicmVsZWFzZUNoYW5uZWwiOiJzdGFibGUiLCJzY2hlbWFWZXJzaW9uIjoiMS4wIiwic3VtbWFyeSI6IldpbmRvdyB0aWxpbmcgZm9yIE1hYyIsInN1cHBvcnRlZEFyY2hpdGVjdHVyZXMiOlsiYXJtNjQiXSwid2Vic2l0ZVVSTCI6Imh0dHBzOlwvXC9tb2RhaW5ub3ZhdGlvbi5jb21cL21vZGF0aWxlIn0seyJhdmFpbGFiaWxpdHkiOiJhdmFpbGFibGUiLCJidW5kbGVJZCI6ImNvbS5tb2RhaW5ub3ZhdGlvbi5tb2RhYmFyIiwiZGlzcGxheU5hbWUiOiJtb2RhQmFyIiwibWluaW11bU1hY09TIjoiMTUuMCIsInByb2R1Y3RJZCI6Im1vZGEuYmFyIiwicmVsZWFzZUNoYW5uZWwiOiJzdGFibGUiLCJzY2hlbWFWZXJzaW9uIjoiMS4wIiwic3VtbWFyeSI6Ik1lbnUgYmFyIG1hbmFnZXIgZm9yIE1hYyIsInN1cHBvcnRlZEFyY2hpdGVjdHVyZXMiOlsiYXJtNjQiXSwid2Vic2l0ZVVSTCI6Imh0dHBzOlwvXC9tb2RhaW5ub3ZhdGlvbi5jb21cL21vZGFiYXIifV0sInJlbGVhc2VzIjpbeyJhcnRpZmFjdHMiOlt7ImFyY2hpdGVjdHVyZSI6ImFybTY0IiwiaWQiOiJtb2RhLnBhc3RlLTAuMy4xLWFybTY0LWRtZyIsImtpbmQiOiJkbWciLCJzY2hlbWFWZXJzaW9uIjoiMS4wIiwic2hhMjU2IjoiN2VjOGI1YzM4MDg5MjQyOGYxYTAyYjAzZjhjOTdiZmY1MTFmMzgwNmY0Yjk1MTQ3MjRlOGZkNWM4ZDA0ZDg5ZiIsInNpZ25hdHVyZVN0YXR1cyI6InNlbGZTaWduZWQiLCJzaXplSW5CeXRlcyI6Mjc0MzQ2MywidXJsIjoiaHR0cHM6XC9cL2dpdGh1Yi5jb21cL01vZGFJbm5vdmF0aW9uXC9tb2RhcGFzdGVcL3JlbGVhc2VzXC9kb3dubG9hZFwvdjAuMy4xXC9tb2RhUGFzdGUtMC4zLjEtYXJtNjQuZG1nIn1dLCJidWlsZCI6IjQiLCJpZCI6Im1vZGEucGFzdGUtMC4zLjEiLCJtaW5pbXVtTWFjT1MiOiIxNS4wIiwicHJvZHVjdElkIjoibW9kYS5wYXN0ZSIsInB1Ymxpc2hlZEF0IjoiMjAyNi0xMi0yMFQxNDoyMzoxM1oiLCJzY2hlbWFWZXJzaW9uIjoiMS4wIiwidmVyc2lvbiI6IjAuMy4xIn0seyJhcnRpZmFjdHMiOlt7ImFyY2hpdGVjdHVyZSI6ImFybTY0IiwiaWQiOiJtb2RhLnNob3QtMC4xNy4xLWFybTY0LWRtZyIsImtpbmQiOiJkbWciLCJzY2hlbWFWZXJzaW9uIjoiMS4wIiwic2hhMjU2IjoiMDg3ODE2NDcyNDJmMTU0MWZhOGE2NzdhMTAxYzI1MzJmOWRkMGM5MDA5Y2FiMjhmZmFlZTlmYmZiMTY3Y2I5NSIsInNpZ25hdHVyZVN0YXR1cyI6InNlbGZTaWduZWQiLCJzaXplSW5CeXRlcyI6NjIyMzMzMiwidXJsIjoiaHR0cHM6XC9cL2dpdGh1Yi5jb21cL01vZGFJbm5vdmF0aW9uXC9tb2Rhc2hvdFwvcmVsZWFzZXNcL2Rvd25sb2FkXC92MC4xNy4xXC9tb2RhU2hvdC0wLjE3LjEtYXJtNjQuZG1nIn1dLCJidWlsZCI6IjI5IiwiaWQiOiJtb2RhLnNob3QtMC4xNy4xIiwibWluaW11bU1hY09TIjoiMTUuMCIsInByb2R1Y3RJZCI6Im1vZGEuc2hvdCIsInB1Ymxpc2hlZEF0IjoiMjAyNi0xMi0yMFQxNDoyNjo1N1oiLCJzY2hlbWFWZXJzaW9uIjoiMS4wIiwidmVyc2lvbiI6IjAuMTcuMSJ9LHsiYXJ0aWZhY3RzIjpbeyJhcmNoaXRlY3R1cmUiOiJhcm02NCIsImlkIjoibW9kYS50aWxlLTAuMTAuMS1hcm02NC1kbWciLCJraW5kIjoiZG1nIiwic2NoZW1hVmVyc2lvbiI6IjEuMCIsInNoYTI1NiI6IjdmZTAzMGNlN2FkYWRmNjc4YzA2ZTJhM2Y5MTIwYmMwNTgwM2IxNTg5OGQ5MTU1MjE0ZGFhYzkyNWIyMzA1ZTEiLCJzaWduYXR1cmVTdGF0dXMiOiJzZWxmU2lnbmVkIiwic2l6ZUluQnl0ZXMiOjQwMjc0MzQsInVybCI6Imh0dHBzOlwvXC9naXRodWIuY29tXC9Nb2RhSW5ub3ZhdGlvblwvbW9kYXRpbGVcL3JlbGVhc2VzXC9kb3dubG9hZFwvdjAuMTAuMVwvbW9kYVRpbGUtMC4xMC4xLWFybTY0LmRtZyJ9XSwiYnVpbGQiOiIyMCIsImlkIjoibW9kYS50aWxlLTAuMTAuMSIsIm1pbmltdW1NYWNPUyI6IjE1LjAiLCJwcm9kdWN0SWQiOiJtb2RhLnRpbGUiLCJwdWJsaXNoZWRBdCI6IjIwMjYtMTItMjBUMTQ6MjM6MjFaIiwic2NoZW1hVmVyc2lvbiI6IjEuMCIsInZlcnNpb24iOiIwLjEwLjEifSx7ImFydGlmYWN0cyI6W3siYXJjaGl0ZWN0dXJlIjoiYXJtNjQiLCJpZCI6Im1vZGEuYmFyLTAuOC4xLWFybTY0LWRtZyIsImtpbmQiOiJkbWciLCJzY2hlbWFWZXJzaW9uIjoiMS4wIiwic2hhMjU2IjoiMDVhNzAzNzJjYmQ1YTI4NDhiMTYwNjU3MzNjZjJiODA4YTlkNjg2ZDc0NjIxZDg5NjllZDgzNTU4ODg1NjBjZiIsInNpZ25hdHVyZVN0YXR1cyI6InNlbGZTaWduZWQiLCJzaXplSW5CeXRlcyI6NDM1Mjc0NiwidXJsIjoiaHR0cHM6XC9cL2dpdGh1Yi5jb21cL01vZGFJbm5vdmF0aW9uXC9tb2RhYmFyXC9yZWxlYXNlc1wvZG93bmxvYWRcL3YwLjguMVwvbW9kYUJhci0wLjguMS1hcm02NC5kbWcifV0sImJ1aWxkIjoiMTYiLCJpZCI6Im1vZGEuYmFyLTAuOC4xIiwibWluaW11bU1hY09TIjoiMTUuMCIsInByb2R1Y3RJZCI6Im1vZGEuYmFyIiwicHVibGlzaGVkQXQiOiIyMDI2LTEyLTIwVDE0OjIzOjI2WiIsInNjaGVtYVZlcnNpb24iOiIxLjAiLCJ2ZXJzaW9uIjoiMC44LjEifV0sInNjaGVtYVZlcnNpb24iOiIxLjAiLCJzZXF1ZW5jZSI6MX0=",
  "schemaVersion" : "1.0",
  "signature" : "flScFcziRpnVBC7rO0zn2yO7u+LGjSTqS5+hYNsJJERxKCQHnGVNy2riV5L0idxpj\/wDKZCShzVlZxrAreldCg=="
}
EOF
LIVE_RES=$("$TOOL_BIN" verify --input "$LIVE_FIXTURE" --key-id "moda-hub-v1" \
    --public-key-base64 "$PROD_PUB_B64" --expected-sequence 1)
assert_eq "$(jq -r '[.sequence,.productsCount,.releasesCount]|join(",")' <<< "$LIVE_RES")" "1,4,4" "live verify"
pass "verifies real ModaKit live product-index.json with production public key"

# 2. keygen --output writes atomic 0600 even under umask 022
KEY_FILE="$TMP_DIR/nested/key.json"; OTHER_KEY_FILE="$TMP_DIR/other-key.json"
(umask 022 && "$TOOL_BIN" keygen --key-id "moda-hub-v1" --output "$KEY_FILE")
"$TOOL_BIN" keygen --key-id "moda-hub-v1" --output "$OTHER_KEY_FILE"
assert_eq "$(stat -f %Lp "$KEY_FILE")" "600" "keygen private key mode must be 600"
PRIV_B64=$(jq -r '.privateKeyBase64' "$KEY_FILE"); PUB_B64=$(jq -r '.publicKeyBase64' "$KEY_FILE")
OTHER_PUB_B64=$(jq -r '.publicKeyBase64' "$OTHER_KEY_FILE")
pass "keygen --output creates parent dir and writes private key with mode 0600"

# 3. Verified key rotation (--previous-public-key-base64) + wrong previous key fail-closed
BASELINE_INDEX="$TMP_DIR/baseline.json"; INIT_BATCH="$TMP_DIR/init.json"
jq -n '[{productId:"moda.shot",version:"0.17.1",build:"29",publishedAt:"2026-12-20T14:26:57Z",artifactUrl:"https://github.com/ModaInnovation/modashot/releases/download/v0.17.1/modaShot-0.17.1-arm64.dmg",sha256:"08781647242f1541fa8a677a101c2532f9dd0c9009cab28ffaee9fbfb167cb95",sizeInBytes:6223332,architecture:"arm64",signatureStatus:"selfSigned"}]' > "$INIT_BATCH"
if "$TOOL_BIN" update --input "$LIVE_FIXTURE" --updates-json "$INIT_BATCH" --output "$BASELINE_INDEX" \
    --signing-key-file "$KEY_FILE" --key-id "moda-hub-v1" --previous-public-key-base64 "$OTHER_PUB_B64" --previous-key-id "moda-hub-v1" >/dev/null 2>&1; then
    fail "expected wrong previous public key to fail-closed during rotation"
fi
"$TOOL_BIN" update --input "$LIVE_FIXTURE" --updates-json "$INIT_BATCH" --output "$BASELINE_INDEX" \
    --signing-key-file "$KEY_FILE" --key-id "moda-hub-v1" --previous-public-key-base64 "$PROD_PUB_B64" --previous-key-id "moda-hub-v1" \
    --generated-at "2026-12-21T00:00:00Z" >/dev/null
"$TOOL_BIN" verify --input "$BASELINE_INDEX" --public-key-base64 "$PUB_B64" --key-id "moda-hub-v1" --expected-sequence 2 >/dev/null
pass "key rotation verifies previous envelope with --previous-public-key-base64 and rejects wrong key"

# 4. Schema forward protection (1.1 verify passes, 1.1 update fails fail-closed) + minimumMacOS validation
SCHEMA11_ENV="$TMP_DIR/schema11.json"
swift -e '
import CryptoKit; import Foundation
let key = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(base64Encoded: CommandLine.arguments[1])!)
let payload = Data("{\"entitlements\":[],\"futureField\":true,\"generatedAt\":\"2026-12-21T00:00:00Z\",\"products\":[],\"releases\":[],\"schemaVersion\":\"1.1\",\"sequence\":5}".utf8)
var msg = Data("ModaReleaseProtocol|1.1".utf8); msg.append(0); msg.append(Data("moda-hub-v1".utf8)); msg.append(0); msg.append(payload)
let sig = try key.signature(for: msg).base64EncodedString()
let env: [String: String] = ["keyId":"moda-hub-v1","payload":payload.base64EncodedString(),"schemaVersion":"1.1","signature":sig]
try JSONSerialization.data(withJSONObject: env, options: [.sortedKeys]).write(to: URL(fileURLWithPath: CommandLine.arguments[2]))
' "$PRIV_B64" "$SCHEMA11_ENV"
"$TOOL_BIN" verify --input "$SCHEMA11_ENV" --public-key-base64 "$PUB_B64" --key-id "moda-hub-v1" --expected-sequence 5 >/dev/null
if "$TOOL_BIN" update --input "$SCHEMA11_ENV" --updates-json "$INIT_BATCH" --output "$TMP_DIR/out11.json" --signing-key-file "$KEY_FILE" >/dev/null 2>&1; then
    fail "expected update to reject 1.1 schema fail-closed"
fi
BAD_OS_BATCH="$TMP_DIR/bad-os.json"
jq -n '[{productId:"moda.shot",minimumMacOS:"15"}]' > "$BAD_OS_BATCH"
if "$TOOL_BIN" update --input "$BASELINE_INDEX" --updates-json "$BAD_OS_BATCH" --output "$TMP_DIR/bad-os-out.json" --signing-key-file "$KEY_FILE" >/dev/null 2>&1; then
    fail "expected invalid minimumMacOS='15' to be rejected"
fi
pass "schema 1.1 verify passes while update fails fail-closed, and invalid minimumMacOS is rejected"

# Local release fixtures
DMG_SHOT="$TMP_DIR/modaShot-0.17.2-arm64.dmg"; printf 'fake-modashot-0.17.2-dmg' > "$DMG_SHOT"
DMG_SHOT_SHA=$(sha256_of "$DMG_SHOT"); DMG_SHOT_SIZE=$(file_size "$DMG_SHOT")
PLIST_SHOT="$TMP_DIR/Info.plist"
cat > "$PLIST_SHOT" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>modaShot</string><key>CFBundleIdentifier</key><string>com.modashot.capture</string>
  <key>CFBundleShortVersionString</key><string>0.17.2</string><key>CFBundleVersion</key><string>30</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
</dict></plist>
EOF
LATEST_SHOT="$TMP_DIR/latest.json"
jq -n --arg url "https://dl.modainnovation.com/modashot/v0.17.2/modaShot-0.17.2-arm64.dmg" --arg sha "$DMG_SHOT_SHA" --argjson size "$DMG_SHOT_SIZE" \
    '{app:"modashot",tag:"v0.17.2",version:"0.17.2",asset:"modaShot-0.17.2-arm64.dmg",url:$url,sha256:$sha,size:$size,publishedAt:"2026-12-21T12:00:00Z"}' > "$LATEST_SHOT"

# Mock R2 + Fallback HTTP server with configurable modes
STATE_DIR="$TMP_DIR/state"; mkdir -p "$STATE_DIR"
LOG_FILE="$TMP_DIR/req.jsonl"; PORT_FILE="$TMP_DIR/port"; MODE_FILE="$TMP_DIR/mode.json"
FB_FILE="$TMP_DIR/fallback.json"; cp "$BASELINE_INDEX" "$FB_FILE"
printf '{}' > "$MODE_FILE"

python3 - "$STATE_DIR" "$FB_FILE" "$LOG_FILE" "$PORT_FILE" "$MODE_FILE" <<'PY' &
import hashlib, json, os, sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
sdir, fb, logp, portp, modep = sys.argv[1:6]
r2f, r2e = os.path.join(sdir, "obj.json"), os.path.join(sdir, "obj.etag")
def cfg(): return json.load(open(modep))
def save_cfg(c): json.dump(c, open(modep, "w"))
def get_etag(): return open(r2e).read().strip() if os.path.exists(r2e) else None
def put_obj(b):
    et = f'"{hashlib.sha256(b).hexdigest()[:16]}"'
    open(r2f, "wb").write(b); open(r2e, "w").write(et); return et
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): return
    def _log(self, m, s):
        open(logp, "a").write(json.dumps({"m":m,"p":self.path,"s":s,"ct":self.headers.get("Content-Type",""),"cc":self.headers.get("Cache-Control",""),"im":self.headers.get("If-Match",""),"inm":self.headers.get("If-None-Match","")})+"\n")
    def _send(self, code, data=b"", ct=None, et=None):
        self.send_response(code)
        if ct: self.send_header("Content-Type", ct)
        if et: self.send_header("ETag", et)
        self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    def do_GET(self):
        c = cfg()
        if self.path == "/.well-known/moda/product-index.json":
            self._log("GET", 200); return self._send(200, open(fb, "rb").read(), "application/json")
        if not os.path.exists(r2f): self._log("GET", 404); return self._send(404)
        b = open(r2f, "rb").read()
        if c.get("corrupt_readback"):
            env = json.loads(b); env["signature"] = "A"*86+"=="; b = json.dumps(env).encode()
        et = get_etag()
        fmt = c.get("etag_format", "normal")
        if et and fmt == "weak": et = f"W/{et}  "
        elif et and fmt == "bare": et = et.strip('"')
        self._log("GET", 200); self._send(200, b, "application/json", et)
    def do_PUT(self):
        c = cfg()
        b = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        rem = int(c.get("conflicts", 0))
        if rem > 0:
            c["conflicts"] = rem - 1; save_cfg(c)
            if c.get("concurrent_file") and os.path.exists(c["concurrent_file"]): put_obj(open(c["concurrent_file"], "rb").read())
            self._log("PUT", 412); return self._send(412, b'{"success":false}', "application/json")
        ex, cur = os.path.exists(r2f), get_etag()
        if (self.headers.get("If-None-Match") == "*" and ex) or (self.headers.get("If-Match") and (not ex or self.headers.get("If-Match") != cur)):
            self._log("PUT", 412); return self._send(412)
        et = put_obj(b)
        if c.get("post_put_replace") and os.path.exists(c["post_put_replace"]):
            rep = c.pop("post_put_replace"); save_cfg(c)
            et = put_obj(open(rep, "rb").read())
        self._log("PUT", 200)
        self._send(200, json.dumps({"success":True,"result":{"etag":et.strip('"'),"size":len(b)}}).encode(), "application/json", et)
srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
open(portp, "w").write(str(srv.server_address[1])); srv.serve_forever()
PY
MOCK_PID=$!
for _ in $(seq 1 50); do [[ -s "$PORT_FILE" ]] && break; sleep 0.05; done
MOCK_PORT=$(cat "$PORT_FILE")
MOCK_API="http://127.0.0.1:${MOCK_PORT}/client/v4"
MOCK_FB="http://127.0.0.1:${MOCK_PORT}/.well-known/moda/product-index.json"
stored_doc() { jq -r '.payload' "$STATE_DIR/obj.json" | base64 -d; }

# 5. R2 404 fallback tampered envelope fails fail-closed without PUT
jq '.signature = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=="' "$BASELINE_INDEX" > "$FB_FILE"
: > "$LOG_FILE"
if CLOUDFLARE_ACCOUNT_ID="$ACCOUNT_ID" CLOUDFLARE_R2_API_TOKEN="tok" MODA_PRODUCT_INDEX_SIGNING_KEY="$PRIV_B64" \
    bash "$UPDATE_SCRIPT" --api-base-url "$MOCK_API" --fallback-index-url "$MOCK_FB" \
    --product-id "moda.shot" --dmg "$DMG_SHOT" --info-plist "$PLIST_SHOT" --latest-json "$LATEST_SHOT" --retry-delay 0 >/dev/null 2>&1; then
    fail "expected tampered 404 fallback envelope to fail-closed"
fi
python3 - "$LOG_FILE" <<'PY'
import json, sys
r = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
assert [x["m"] for x in r] == ["GET", "GET"] and all(x["m"] != "PUT" for x in r), r
PY
cp "$BASELINE_INDEX" "$FB_FILE"
pass "R2 404 tampered fallback envelope fails fail-closed without issuing PUT"

# 6. 404 fallback init + If-None-Match: * + raw Base64 env signing key
: > "$LOG_FILE"
CLOUDFLARE_ACCOUNT_ID="$ACCOUNT_ID" CLOUDFLARE_R2_API_TOKEN="tok" MODA_PRODUCT_INDEX_SIGNING_KEY="$PRIV_B64" \
bash "$UPDATE_SCRIPT" --api-base-url "$MOCK_API" --fallback-index-url "$MOCK_FB" \
    --product-id "moda.shot" --dmg "$DMG_SHOT" --info-plist "$PLIST_SHOT" --latest-json "$LATEST_SHOT" --retry-delay 0 >/dev/null
python3 - "$LOG_FILE" "$ACCOUNT_ID" <<'PY'
import json, sys
r = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
p = f"/client/v4/accounts/{sys.argv[2]}/r2/buckets/moda-releases/objects/hub/product-index.json"
assert [(x["m"], x["p"], x["s"]) for x in r] == [("GET",p,404),("GET","/.well-known/moda/product-index.json",200),("PUT",p,200),("GET",p,200)], r
assert r[2]["inm"] == "*" and r[2]["im"] == "" and r[2]["ct"] == "application/json; charset=utf-8" and r[2]["cc"] == "public, max-age=60, stale-while-revalidate=300", r[2]
PY
DOC3=$(stored_doc)
assert_eq "$(jq -r '.sequence' <<< "$DOC3")" "3" "seq=3"
assert_eq "$(jq -r '.products[]|select(.productId=="moda.shot")|.summary' <<< "$DOC3")" "Screen capture and recording for Mac" "preserved summary"
assert_eq "$(jq -r '[.releases[]|select(.productId=="moda.shot")|.version]|join(",")' <<< "$DOC3")" "0.17.2,0.17.1" "kept history"
pass "404 fallback initializes with If-None-Match: *, sequence=3, preserves fields and history"

# 7. Weak & bare ETag normalization + hot-load new beta product + channel preservation
DMG_NOTES="$TMP_DIR/modaNotes-1.0.0-arm64.dmg"; printf 'fake-notes-dmg' > "$DMG_NOTES"
printf '{"etag_format":"weak"}' > "$MODE_FILE"; : > "$LOG_FILE"
CLOUDFLARE_ACCOUNT_ID="$ACCOUNT_ID" CLOUDFLARE_R2_API_TOKEN="tok" \
bash "$UPDATE_SCRIPT" --api-base-url "$MOCK_API" --signing-key-file "$KEY_FILE" \
    --product-id "moda.notes" --bundle-id "com.modainnovation.modanotes" --display-name "modaNotes" \
    --summary "Quick notes for Mac" --website-url "https://modainnovation.com/modanotes" --release-channel "beta" \
    --slug "modanotes" --tag "v1.0.0" --build "1" --minimum-macos "15.0" --dmg "$DMG_NOTES" --retry-delay 0 >/dev/null
python3 - "$LOG_FILE" <<'PY'
import json, sys
r = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
assert r[1]["im"].startswith('"') and r[1]["im"].endswith('"') and not r[1]["im"].startswith('W/'), r[1]
PY
printf '{"etag_format":"bare"}' > "$MODE_FILE"; : > "$LOG_FILE"
CLOUDFLARE_ACCOUNT_ID="$ACCOUNT_ID" CLOUDFLARE_R2_API_TOKEN="tok" \
bash "$UPDATE_SCRIPT" --api-base-url "$MOCK_API" --signing-key-file "$KEY_FILE" \
    --product-id "moda.notes" --slug "modanotes" --tag "v1.0.1" --build "2" --dmg "$DMG_NOTES" --retry-delay 0 >/dev/null
assert_eq "$(stored_doc | jq -r '.products[]|select(.productId=="moda.notes")|.releaseChannel')" "beta" "preserved non-stable channel"
printf '{}' > "$MODE_FILE"
pass "weak/bare ETags normalize to quoted If-Match, hot-loads product, and preserves existing releaseChannel"

# 8. HTTP 412 concurrent conflict retry preserves concurrent writer
BAR_UPD="$TMP_DIR/bar.json"; CONC_FILE="$TMP_DIR/concurrent.json"
jq -n '[{productId:"moda.bar",version:"0.8.2",build:"17",publishedAt:"2026-12-21T13:00:00Z",artifactUrl:"https://dl.modainnovation.com/modabar/v0.8.2/modaBar-0.8.2-arm64.dmg",sha256:"1111111111111111111111111111111111111111111111111111111111111111",sizeInBytes:4400000,architecture:"arm64",signatureStatus:"selfSigned"}]' > "$BAR_UPD"
"$TOOL_BIN" update --input "$STATE_DIR/obj.json" --updates-json "$BAR_UPD" --output "$CONC_FILE" --signing-key-file "$KEY_FILE" --key-id "moda-hub-v1" >/dev/null
jq -n --arg f "$CONC_FILE" '{conflicts:2, concurrent_file:$f}' > "$MODE_FILE"; : > "$LOG_FILE"
CLOUDFLARE_ACCOUNT_ID="$ACCOUNT_ID" CLOUDFLARE_R2_API_TOKEN="tok" MODA_PRODUCT_INDEX_SIGNING_KEY="$PRIV_B64" \
bash "$UPDATE_SCRIPT" --api-base-url "$MOCK_API" --product-id "moda.tile" --version "0.10.2" --build "21" \
    --artifact-url "https://dl.modainnovation.com/modatile/v0.10.2/modaTile-0.10.2-arm64.dmg" \
    --sha256 "2222222222222222222222222222222222222222222222222222222222222222" --size-in-bytes 4100000 --retry-delay 0 >/dev/null
python3 - "$LOG_FILE" <<'PY'
import json, sys
r = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
assert [x["s"] for x in r if x["m"] == "PUT"] == [412, 412, 200], r
PY
assert_eq "$(stored_doc | jq -r '[.releases[]|select(.id=="moda.bar-0.8.2" or .id=="moda.tile-0.10.2")]|length')" "2" "both concurrent releases present"
printf '{}' > "$MODE_FILE"
pass "HTTP 412 conflict retries preserve concurrent writer and advance sequence"

# 9. Concurrent read-back: (a) legitimate seq+1 preserving our update passes; (b) lost update retries & recovers
# (a) Pre-build seq+2 envelope containing BOTH paste 0.3.2 (ours) AND bar 0.8.3 (subsequent writer)
PASTE_UPD="$TMP_DIR/paste.json"; BAR3_UPD="$TMP_DIR/bar3.json"; AFTER_A="$TMP_DIR/after-a.json"; AFTER_B="$TMP_DIR/after-b.json"
jq -n '[{productId:"moda.paste",version:"0.3.2",build:"5",publishedAt:"2026-12-21T14:00:00Z",artifactUrl:"https://dl.modainnovation.com/modapaste/v0.3.2/modaPaste-0.3.2-arm64.dmg",sha256:"3333333333333333333333333333333333333333333333333333333333333333",sizeInBytes:2800000,architecture:"arm64",signatureStatus:"selfSigned"}]' > "$PASTE_UPD"
jq -n '[{productId:"moda.bar",version:"0.8.3",build:"18",publishedAt:"2026-12-21T14:01:00Z",artifactUrl:"https://dl.modainnovation.com/modabar/v0.8.3/modaBar-0.8.3-arm64.dmg",sha256:"4444444444444444444444444444444444444444444444444444444444444444",sizeInBytes:4500000,architecture:"arm64",signatureStatus:"selfSigned"}]' > "$BAR3_UPD"
"$TOOL_BIN" update --input "$STATE_DIR/obj.json" --updates-json "$PASTE_UPD" --output "$AFTER_A" --signing-key-file "$KEY_FILE" >/dev/null
"$TOOL_BIN" update --input "$AFTER_A" --updates-json "$BAR3_UPD" --output "$AFTER_B" --signing-key-file "$KEY_FILE" >/dev/null
jq -n --arg f "$AFTER_B" '{post_put_replace:$f}' > "$MODE_FILE"; : > "$LOG_FILE"
CLOUDFLARE_ACCOUNT_ID="$ACCOUNT_ID" CLOUDFLARE_R2_API_TOKEN="tok" MODA_PRODUCT_INDEX_SIGNING_KEY="$PRIV_B64" \
bash "$UPDATE_SCRIPT" --api-base-url "$MOCK_API" --batch-file "$PASTE_UPD" --retry-delay 0 >/dev/null
python3 - "$LOG_FILE" <<'PY'
import json, sys
r = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
assert [x["m"] for x in r] == ["GET", "PUT", "GET"], f"should pass without retry when seq+1 preserves update: {r}"
PY
# (b) Simulate silent overwrite (replaces with bar 0.8.4 at same seq WITHOUT tile 0.10.3) -> must detect exit 42 & retry!
TILE3_UPD="$TMP_DIR/tile3.json"; BAR4_UPD="$TMP_DIR/bar4.json"; LOST_ENV="$TMP_DIR/lost.json"
jq -n '[{productId:"moda.tile",version:"0.10.3",build:"22",publishedAt:"2026-12-21T14:02:00Z",artifactUrl:"https://dl.modainnovation.com/modatile/v0.10.3/modaTile-0.10.3-arm64.dmg",sha256:"5555555555555555555555555555555555555555555555555555555555555555",sizeInBytes:4200000,architecture:"arm64",signatureStatus:"selfSigned"}]' > "$TILE3_UPD"
jq -n '[{productId:"moda.bar",version:"0.8.4",build:"19",publishedAt:"2026-12-21T14:02:30Z",artifactUrl:"https://dl.modainnovation.com/modabar/v0.8.4/modaBar-0.8.4-arm64.dmg",sha256:"6666666666666666666666666666666666666666666666666666666666666666",sizeInBytes:4600000,architecture:"arm64",signatureStatus:"selfSigned"}]' > "$BAR4_UPD"
"$TOOL_BIN" update --input "$STATE_DIR/obj.json" --updates-json "$BAR4_UPD" --output "$LOST_ENV" --signing-key-file "$KEY_FILE" >/dev/null
jq -n --arg f "$LOST_ENV" '{post_put_replace:$f}' > "$MODE_FILE"; : > "$LOG_FILE"
CLOUDFLARE_ACCOUNT_ID="$ACCOUNT_ID" CLOUDFLARE_R2_API_TOKEN="tok" MODA_PRODUCT_INDEX_SIGNING_KEY="$PRIV_B64" \
bash "$UPDATE_SCRIPT" --api-base-url "$MOCK_API" --batch-file "$TILE3_UPD" --retry-delay 0 >/dev/null
python3 - "$LOG_FILE" <<'PY'
import json, sys
r = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
assert [x["m"] for x in r] == ["GET", "PUT", "GET", "GET", "PUT", "GET"], f"expected retry after lost read-back: {r}"
PY
assert_eq "$(stored_doc | jq -r '[.releases[]|select(.id=="moda.bar-0.8.4" or .id=="moda.tile-0.10.3")]|length')" "2" "recovered both releases"
printf '{}' > "$MODE_FILE"
pass "concurrent read-back passes on legitimate seq+1 and retries to recover lost updates"

# 10. Fail-closed on tampered R2 signature, wrong key, corrupted read-back, and offline dry-run
cp "$STATE_DIR/obj.json" "$TMP_DIR/good.json"
jq '.signature = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=="' "$TMP_DIR/good.json" > "$STATE_DIR/obj.json"
: > "$LOG_FILE"
if CLOUDFLARE_ACCOUNT_ID="$ACCOUNT_ID" CLOUDFLARE_R2_API_TOKEN="tok" MODA_PRODUCT_INDEX_SIGNING_KEY="$PRIV_B64" \
    bash "$UPDATE_SCRIPT" --api-base-url "$MOCK_API" --batch-file "$PASTE_UPD" --retry-delay 0 >/dev/null 2>&1; then
    fail "expected tampered R2 signature to fail-closed"
fi
python3 - "$LOG_FILE" <<'PY'
import json, sys
assert all(json.loads(l)["m"] == "GET" for l in open(sys.argv[1]) if l.strip())
PY
cp "$TMP_DIR/good.json" "$STATE_DIR/obj.json"
if CLOUDFLARE_ACCOUNT_ID="$ACCOUNT_ID" CLOUDFLARE_R2_API_TOKEN="tok" \
    bash "$UPDATE_SCRIPT" --api-base-url "$MOCK_API" --signing-key-file "$OTHER_KEY_FILE" --batch-file "$PASTE_UPD" --retry-delay 0 >/dev/null 2>&1; then
    fail "expected wrong signing key to fail-closed"
fi
printf '{"corrupt_readback":true}' > "$MODE_FILE"
if CLOUDFLARE_ACCOUNT_ID="$ACCOUNT_ID" CLOUDFLARE_R2_API_TOKEN="tok" MODA_PRODUCT_INDEX_SIGNING_KEY="$PRIV_B64" \
    bash "$UPDATE_SCRIPT" --api-base-url "$MOCK_API" --batch-file "$PASTE_UPD" --retry-delay 0 >/dev/null 2>&1; then
    fail "expected corrupted read-back to fail immediately"
fi
printf '{}' > "$MODE_FILE"
OFFLINE_OUT="$TMP_DIR/offline.json"
MODA_PRODUCT_INDEX_SIGNING_KEY="$PRIV_B64" \
bash "$UPDATE_SCRIPT" --input-index "$BASELINE_INDEX" --batch-file "$PASTE_UPD" --output "$OFFLINE_OUT" --dry-run >/dev/null
"$TOOL_BIN" verify --input "$OFFLINE_OUT" --public-key-base64 "$PUB_B64" --key-id "moda-hub-v1" --expected-sequence 3 --assert-updates-json "$PASTE_UPD" >/dev/null
pass "fail-closed tampered/wrong-key/corrupt-readback rejected and offline dry-run verified"

echo "ALL PRODUCT INDEX TESTS PASSED"
