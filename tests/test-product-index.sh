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
    --public-key-base64 "nsUxYvOOZ/rQw3nrmCgT54EyyT3JmPk4//MzsrZCENc=" --expected-sequence 1)
assert_eq "$(jq -r '[.sequence,.productsCount,.releasesCount]|join(",")' <<< "$LIVE_RES")" "1,4,4" "live verify"
pass "verifies real ModaKit live product-index.json with production public key"

# Ephemeral test Ed25519 keypairs (never real keys)
KEY_FILE="$TMP_DIR/key.json"; OTHER_KEY_FILE="$TMP_DIR/other-key.json"
"$TOOL_BIN" keygen --key-id "moda-hub-v1" --output "$KEY_FILE"
"$TOOL_BIN" keygen --key-id "moda-hub-v1" --output "$OTHER_KEY_FILE"
PRIV_B64=$(jq -r '.privateKeyBase64' "$KEY_FILE"); PUB_B64=$(jq -r '.publicKeyBase64' "$KEY_FILE")

BASELINE_INDEX="$TMP_DIR/baseline.json"; SEED_DOC="$TMP_DIR/seed.json"; INIT_BATCH="$TMP_DIR/init.json"
jq -n '[{productId:"moda.shot",version:"0.17.1",build:"29",publishedAt:"2026-12-20T14:26:57Z",artifactUrl:"https://github.com/ModaInnovation/modashot/releases/download/v0.17.1/modaShot-0.17.1-arm64.dmg",sha256:"08781647242f1541fa8a677a101c2532f9dd0c9009cab28ffaee9fbfb167cb95",sizeInBytes:6223332,architecture:"arm64",signatureStatus:"selfSigned"}]' > "$INIT_BATCH"
LIVE_PAYLOAD=$(jq -r '.payload' "$LIVE_FIXTURE" | base64 -d | jq -c '.sequence = 0' | base64 | tr -d '\n')
jq -n --arg payload "$LIVE_PAYLOAD" '{schemaVersion:"1.0",keyId:"seed",payload:$payload,signature:"AAAA"}' > "$SEED_DOC"
"$TOOL_BIN" update --input "$SEED_DOC" --updates-json "$INIT_BATCH" --output "$BASELINE_INDEX" \
    --signing-key-file "$KEY_FILE" --key-id "moda-hub-v1" --allow-key-rotation true --generated-at "2026-12-21T00:00:00Z" >/dev/null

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

STATE_DIR="$TMP_DIR/state"; mkdir -p "$STATE_DIR"
LOG_FILE="$TMP_DIR/req.jsonl"; PORT_FILE="$TMP_DIR/port"; CONFLICT_FILE="$TMP_DIR/conflicts"
CONCURRENT_INDEX="$TMP_DIR/concurrent.json"; CORRUPT_FILE="$TMP_DIR/corrupt"
printf '0' > "$CONFLICT_FILE"; printf '0' > "$CORRUPT_FILE"

python3 - "$STATE_DIR" "$BASELINE_INDEX" "$LOG_FILE" "$PORT_FILE" "$CONFLICT_FILE" "$CONCURRENT_INDEX" "$CORRUPT_FILE" <<'PY' &
import hashlib, json, os, sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
sdir, fb, logp, portp, confp, concp, corrp = sys.argv[1:8]
r2f, r2e = os.path.join(sdir, "obj.json"), os.path.join(sdir, "obj.etag")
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
        if self.path == "/.well-known/moda/product-index.json":
            self._log("GET", 200); return self._send(200, open(fb, "rb").read(), "application/json")
        if not os.path.exists(r2f): self._log("GET", 404); return self._send(404)
        b = open(r2f, "rb").read()
        if open(corrp).read().strip() == "1":
            env = json.loads(b); env["signature"] = "A"*86+"=="; b = json.dumps(env).encode()
        self._log("GET", 200); self._send(200, b, "application/json", get_etag())
    def do_PUT(self):
        b = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        rem = int(open(confp).read().strip() or "0")
        if rem > 0:
            open(confp, "w").write(str(rem - 1))
            if os.path.exists(concp): put_obj(open(concp, "rb").read())
            self._log("PUT", 412); return self._send(412, b'{"success":false}', "application/json")
        ex, cur = os.path.exists(r2f), get_etag()
        if (self.headers.get("If-None-Match") == "*" and ex) or (self.headers.get("If-Match") and (not ex or self.headers.get("If-Match") != cur)):
            self._log("PUT", 412); return self._send(412)
        et = put_obj(b); self._log("PUT", 200)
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

# 2. 404 fallback + If-None-Match: * + raw Base64 env signing key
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
DOC2=$(stored_doc)
assert_eq "$(jq -r '.sequence' <<< "$DOC2")" "2" "seq=2"
assert_eq "$(jq -r '.products[]|select(.productId=="moda.shot")|.summary' <<< "$DOC2")" "Screen capture and recording for Mac" "preserved summary"
assert_eq "$(jq -r '[.releases[]|select(.productId=="moda.shot")|.version]|join(",")' <<< "$DOC2")" "0.17.2,0.17.1" "kept history"
pass "404 fallback initializes with If-None-Match: *, sequence=2, preserves fields and history"

# 3. Normal update with If-Match + JSON signing key file + hot-load new product
DMG_NOTES="$TMP_DIR/modaNotes-1.0.0-arm64.dmg"; printf 'fake-notes-dmg' > "$DMG_NOTES"
: > "$LOG_FILE"
CLOUDFLARE_ACCOUNT_ID="$ACCOUNT_ID" CLOUDFLARE_R2_API_TOKEN="tok" \
bash "$UPDATE_SCRIPT" --api-base-url "$MOCK_API" --signing-key-file "$KEY_FILE" \
    --product-id "moda.notes" --bundle-id "com.modainnovation.modanotes" --display-name "modaNotes" \
    --summary "Quick notes for Mac" --website-url "https://modainnovation.com/modanotes" --release-channel "stable" \
    --slug "modanotes" --tag "v1.0.0" --build "1" --minimum-macos "15.0" --dmg "$DMG_NOTES" --retry-delay 0 >/dev/null
python3 - "$LOG_FILE" <<'PY'
import json, sys
r = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
assert [x["m"] for x in r] == ["GET","PUT","GET"] and r[1]["im"].startswith('"') and r[1]["inm"] == "", r
PY
DOC3=$(stored_doc)
assert_eq "$(jq -r '[.sequence,(.products|length)]|join(",")' <<< "$DOC3")" "3,5" "hot-load new product"
pass "normal update uses If-Match, supports JSON key file, and hot-loads new product"

# 4. HTTP 412 concurrent conflict retry preserves concurrent writer
BAR_UPD="$TMP_DIR/bar.json"
jq -n '[{productId:"moda.bar",version:"0.8.2",build:"17",publishedAt:"2026-12-21T13:00:00Z",artifactUrl:"https://dl.modainnovation.com/modabar/v0.8.2/modaBar-0.8.2-arm64.dmg",sha256:"1111111111111111111111111111111111111111111111111111111111111111",sizeInBytes:4400000,architecture:"arm64",signatureStatus:"selfSigned"}]' > "$BAR_UPD"
"$TOOL_BIN" update --input "$STATE_DIR/obj.json" --updates-json "$BAR_UPD" --output "$CONCURRENT_INDEX" --signing-key-file "$KEY_FILE" --key-id "moda-hub-v1" >/dev/null
printf '2' > "$CONFLICT_FILE"; : > "$LOG_FILE"
CLOUDFLARE_ACCOUNT_ID="$ACCOUNT_ID" CLOUDFLARE_R2_API_TOKEN="tok" MODA_PRODUCT_INDEX_SIGNING_KEY="$PRIV_B64" \
bash "$UPDATE_SCRIPT" --api-base-url "$MOCK_API" --product-id "moda.tile" --version "0.10.2" --build "21" \
    --artifact-url "https://dl.modainnovation.com/modatile/v0.10.2/modaTile-0.10.2-arm64.dmg" \
    --sha256 "2222222222222222222222222222222222222222222222222222222222222222" --size-in-bytes 4100000 --retry-delay 0 >/dev/null
python3 - "$LOG_FILE" <<'PY'
import json, sys
r = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
assert [x["s"] for x in r if x["m"] == "PUT"] == [412, 412, 200], r
PY
DOC5=$(stored_doc)
assert_eq "$(jq -r '.sequence' <<< "$DOC5")" "5" "seq after 412 retry"
assert_eq "$(jq -r '[.releases[]|select(.id=="moda.bar-0.8.2" or .id=="moda.tile-0.10.2")]|length' <<< "$DOC5")" "2" "both concurrent releases present"
pass "HTTP 412 conflict retries preserve concurrent writer and advance sequence"

# 5. Batch mode updates multiple apps in one sequence increment
BATCH="$TMP_DIR/batch.json"
jq -n '[{productId:"moda.paste",version:"0.3.1",build:"4",publishedAt:"2026-12-20T14:23:13Z",artifactUrl:"https://dl.modainnovation.com/modapaste/v0.3.1/modaPaste-0.3.1-arm64.dmg",sha256:"7ec8b5c380892428f1a02b03f8c97bff511f3806f4b9514724e8fd5c8d04d89f",sizeInBytes:2743463,architecture:"arm64",signatureStatus:"selfSigned"},{productId:"moda.bar",version:"0.8.1",build:"16",publishedAt:"2026-12-20T14:23:26Z",artifactUrl:"https://dl.modainnovation.com/modabar/v0.8.1/modaBar-0.8.1-arm64.dmg",sha256:"05a70372cbd5a2848b16065733cf2b808a9d686d74621d8969ed8355888560cf",sizeInBytes:4352746,architecture:"arm64",signatureStatus:"selfSigned"}]' > "$BATCH"
CLOUDFLARE_ACCOUNT_ID="$ACCOUNT_ID" CLOUDFLARE_R2_API_TOKEN="tok" MODA_PRODUCT_INDEX_SIGNING_KEY="$PRIV_B64" \
bash "$UPDATE_SCRIPT" --api-base-url "$MOCK_API" --batch-file "$BATCH" --retry-delay 0 >/dev/null
assert_eq "$(stored_doc | jq -r '.sequence')" "6" "batch seq=6"
assert_eq "$(stored_doc | jq -r '.releases[]|select(.id=="moda.paste-0.3.1")|.artifacts[0].url')" "https://dl.modainnovation.com/modapaste/v0.3.1/modaPaste-0.3.1-arm64.dmg" "batch updated in-place"
pass "batch mode updates multiple products in one atomic sequence increment"

# 6. Fail-closed on tampered signature or wrong key (never issues PUT)
cp "$STATE_DIR/obj.json" "$TMP_DIR/good.json"
jq '.signature = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=="' "$TMP_DIR/good.json" > "$STATE_DIR/obj.json"
: > "$LOG_FILE"
if CLOUDFLARE_ACCOUNT_ID="$ACCOUNT_ID" CLOUDFLARE_R2_API_TOKEN="tok" MODA_PRODUCT_INDEX_SIGNING_KEY="$PRIV_B64" \
    bash "$UPDATE_SCRIPT" --api-base-url "$MOCK_API" --batch-file "$BATCH" --retry-delay 0 >/dev/null 2>&1; then
    fail "expected tampered signature to fail-closed"
fi
python3 - "$LOG_FILE" <<'PY'
import json, sys
assert all(json.loads(l)["m"] == "GET" for l in open(sys.argv[1]) if l.strip())
PY
cp "$TMP_DIR/good.json" "$STATE_DIR/obj.json"
if CLOUDFLARE_ACCOUNT_ID="$ACCOUNT_ID" CLOUDFLARE_R2_API_TOKEN="tok" \
    bash "$UPDATE_SCRIPT" --api-base-url "$MOCK_API" --signing-key-file "$OTHER_KEY_FILE" --batch-file "$BATCH" --retry-delay 0 >/dev/null 2>&1; then
    fail "expected wrong signing key to fail-closed"
fi
pass "fail-closed rejects tampered or wrong-key envelope without overwriting R2"

# 7. Corrupted read-back fails post-upload verification
printf '1' > "$CORRUPT_FILE"
if CLOUDFLARE_ACCOUNT_ID="$ACCOUNT_ID" CLOUDFLARE_R2_API_TOKEN="tok" MODA_PRODUCT_INDEX_SIGNING_KEY="$PRIV_B64" \
    bash "$UPDATE_SCRIPT" --api-base-url "$MOCK_API" --batch-file "$BATCH" --retry-delay 0 >/dev/null 2>&1; then
    fail "expected corrupted read-back to fail"
fi
printf '0' > "$CORRUPT_FILE"
pass "post-upload read-back detects corrupted Ed25519 signature"

# 8. Offline dry-run produces verifiable signed index
OFFLINE_OUT="$TMP_DIR/offline.json"
MODA_PRODUCT_INDEX_SIGNING_KEY="$PRIV_B64" \
bash "$UPDATE_SCRIPT" --input-index "$BASELINE_INDEX" --batch-file "$BATCH" --output "$OFFLINE_OUT" --dry-run >/dev/null
"$TOOL_BIN" verify --input "$OFFLINE_OUT" --public-key-base64 "$PUB_B64" --key-id "moda-hub-v1" --expected-sequence 2 >/dev/null
pass "offline --dry-run produces verifiable signed index"

echo "ALL PRODUCT INDEX TESTS PASSED"
