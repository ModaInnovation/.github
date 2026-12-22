#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
LIB_SCRIPT="$ROOT_DIR/scripts/macos/lib.sh"
GATE_SCRIPT="$ROOT_DIR/scripts/macos/verify-self-update-gate.sh"
SIGN_SCRIPT="$ROOT_DIR/scripts/macos/sign-and-package.sh"
APPCAST_SCRIPT="$ROOT_DIR/scripts/macos/appcast.sh"
UPLOAD_SCRIPT="$ROOT_DIR/scripts/macos/upload-r2-release.sh"

TMP_DIR=$(mktemp -d)
cleanup() {
    if [[ -n "${MOCK_PID:-}" ]]; then kill "$MOCK_PID" 2>/dev/null || true; wait "$MOCK_PID" 2>/dev/null || true; fi
    rm -rf -- "$TMP_DIR"
}
trap cleanup EXIT

pass() { printf 'PASS: %s\n' "$1"; }
fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }

PRIV_KEY_FILE="$TMP_DIR/ed25519.priv"
ALT_PRIV_KEY_FILE="$TMP_DIR/ed25519-alt.priv"
PUB_KEY_B64=$(swift -e 'import Foundation; import CryptoKit
let k = Curve25519.Signing.PrivateKey()
try k.rawRepresentation.base64EncodedData().write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
print(k.publicKey.rawRepresentation.base64EncodedString())' "$PRIV_KEY_FILE")
swift -e 'import Foundation; import CryptoKit
let k = Curve25519.Signing.PrivateKey()
try k.rawRepresentation.base64EncodedData().write(to: URL(fileURLWithPath: CommandLine.arguments[1]))' "$ALT_PRIV_KEY_FILE"
PRIV_KEY_B64=$(cat "$PRIV_KEY_FILE")
ALT_PRIV_KEY_B64=$(cat "$ALT_PRIV_KEY_FILE")

write_modahub_plist() {
    local dest=$1 feed=${2:-https://dl.modainnovation.com/modahub/appcast.xml} pub=${3:-$PUB_KEY_B64} build=${4:-11} ver=${5:-0.2.5}
    cat > "$dest" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Moda Hub</string>
  <key>CFBundleExecutable</key><string>ModaHub</string>
  <key>CFBundleIdentifier</key><string>com.modainnovation.modahub</string>
  <key>CFBundleShortVersionString</key><string>${ver}</string>
  <key>CFBundleVersion</key><string>${build}</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>SUFeedURL</key><string>${feed}</string>
  <key>SUPublicEDKey</key><string>${pub}</string>
  <key>SURequireSignedFeed</key><true/>
  <key>SURequireFeedBundleIdentifier</key><true/>
  <key>SUVerifyUpdateBeforeExtraction</key><true/>
  <key>SUEnableAutomaticChecks</key><true/>
  <key>SUScheduledCheckInterval</key><integer>86400</integer>
  <key>SUAllowsAutomaticUpdates</key><false/>
  <key>SUEnableSystemProfiling</key><false/>
</dict></plist>
EOF
}

# --- Test 1: verify-self-update-gate.sh PR mode ---
PLIST="$TMP_DIR/Info.plist"
write_modahub_plist "$PLIST"
bash "$GATE_SCRIPT" --mode pr --r2-only --plist "$PLIST" --expected-tag v0.2.5 \
    --expected-feed-url "https://dl.modainnovation.com/modahub/appcast.xml" >/dev/null

for req_key in SUFeedURL SUPublicEDKey SURequireSignedFeed SURequireFeedBundleIdentifier \
    SUVerifyUpdateBeforeExtraction SUEnableAutomaticChecks SUScheduledCheckInterval \
    SUAllowsAutomaticUpdates SUEnableSystemProfiling; do
    BAD_PLIST="$TMP_DIR/missing-${req_key}.plist"
    write_modahub_plist "$BAD_PLIST"
    plutil -remove "$req_key" "$BAD_PLIST"
    bash "$GATE_SCRIPT" --mode pr --r2-only --plist "$BAD_PLIST" >/dev/null 2>&1 && fail "accepted missing $req_key"
done

for mut_case in \
    "SURequireSignedFeed:bool:false" "SURequireSignedFeed:string:true" \
    "SUAllowsAutomaticUpdates:bool:true" "SUEnableSystemProfiling:bool:true" \
    "SUScheduledCheckInterval:integer:0" "SUScheduledCheckInterval:bool:true" \
    "SUPublicEDKey:string:not-base64!!!" "SUPublicEDKey:string:MTIzNDU2Nzg5MDEyMzQ1Ng==" \
    "CFBundleVersion:string:0" "CFBundleVersion:string:01" "CFBundleVersion:string:1.2"; do
    IFS=':' read -r k t v <<< "$mut_case"
    BAD_PLIST="$TMP_DIR/mut-${k}-${v}.plist"
    write_modahub_plist "$BAD_PLIST"
    plutil -replace "$k" "-${t}" "$v" "$BAD_PLIST"
    bash "$GATE_SCRIPT" --mode pr --r2-only --plist "$BAD_PLIST" >/dev/null 2>&1 && fail "accepted mutation $mut_case"
done

for bad_feed in \
    "http://dl.modainnovation.com/modahub/appcast.xml" \
    "https://github.com/ModaInnovation/modahub/releases/latest/download/appcast.xml" \
    "https://api.github.com/repos/ModaInnovation/modahub/releases/latest" \
    "https://objects.githubusercontent.com/modahub/appcast.xml"; do
    write_modahub_plist "$TMP_DIR/bad-feed.plist" "$bad_feed"
    bash "$GATE_SCRIPT" --mode pr --r2-only --plist "$TMP_DIR/bad-feed.plist" >/dev/null 2>&1 && fail "accepted feed $bad_feed"
done
pass "verify-self-update-gate.sh PR mode validates Sparkle keys, types, CFBundleVersion, and blocks GitHub URLs"

# --- Test 2: verify-self-update-gate.sh Release mode ---
MOCK_STATE="$TMP_DIR/mock-state.json"
MOCK_LOG="$TMP_DIR/mock-http.jsonl"
PORT_FILE="$TMP_DIR/mock.port"
printf '{"appcast_status":200,"appcast_body":"","r2_objects":{},"pub_overrides":{}}\n' > "$MOCK_STATE"

python3 - "$MOCK_STATE" "$MOCK_LOG" "$PORT_FILE" <<'PY' &
import json, sys, urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
state_path, log_path, port_path = sys.argv[1:4]

class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args): return
    def _log(self, m):
        with open(log_path, "a", encoding="utf-8") as fh: fh.write(json.dumps({"method": m, "path": self.path}) + "\n")
    def do_PUT(self):
        self._log("PUT")
        n = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(n)
        st = json.load(open(state_path))
        if "/objects/" in self.path:
            st["r2_objects"][urllib.parse.unquote(self.path.split("/objects/", 1)[1])] = body.decode("latin1")
            json.dump(st, open(state_path, "w"))
        p = json.dumps({"success": True, "result": {"etag": "e1", "size": n}}).encode()
        self.send_response(200); self.send_header("Content-Type", "application/json"); self.send_header("Content-Length", str(len(p))); self.end_headers(); self.wfile.write(p)
    def _pub(self, head_only):
        self._log("HEAD" if head_only else "GET")
        st = json.load(open(state_path))
        if self.path == "/gate/appcast.xml":
            b = st.get("appcast_body", "").encode("utf-8")
            self.send_response(int(st.get("appcast_status", 200))); self.send_header("Content-Length", str(len(b))); self.end_headers()
            if not head_only: self.wfile.write(b)
            return
        if self.path.startswith("/pub/"):
            k = urllib.parse.unquote(self.path[5:])
            if k in st.get("pub_overrides", {}):
                ov = st["pub_overrides"][k]; b = ov.get("body", "").encode("utf-8")
                self.send_response(int(ov.get("status", 200))); self.send_header("Content-Length", str(ov.get("content_length", len(b)))); self.end_headers()
                if not head_only: self.wfile.write(b)
                return
            if k in st.get("r2_objects", {}):
                raw = st["r2_objects"][k].encode("latin1")
                self.send_response(200); self.send_header("Content-Length", str(len(raw))); self.end_headers()
                if not head_only: self.wfile.write(raw)
                return
        self.send_response(404); self.end_headers()
    def do_GET(self): self._pub(False)
    def do_HEAD(self): self._pub(True)

srv = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
open(port_path, "w").write(str(srv.server_address[1]))
srv.serve_forever()
PY
MOCK_PID=$!
for _ in $(seq 1 50); do [[ -s "$PORT_FILE" ]] && break; sleep 0.05; done
MOCK_PORT=$(cat "$PORT_FILE")
GATE_REMOTE_URL="http://127.0.0.1:${MOCK_PORT}/gate/appcast.xml"

set_gate_remote() {
    python3 -c 'import json,sys; st=json.load(open(sys.argv[1])); st["appcast_status"]=int(sys.argv[2]); st["appcast_body"]=sys.argv[3]; json.dump(st,open(sys.argv[1],"w"))' "$MOCK_STATE" "$1" "$2"
}

REMOTE_VALID_XML='<?xml version="1.0" encoding="utf-8"?><rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><title>Moda Hub</title><sparkle:bundleIdentifier>com.modainnovation.modahub</sparkle:bundleIdentifier><item><sparkle:version>5</sparkle:version><enclosure url="https://dl.modainnovation.com/modahub/v0.2.3/Moda-Hub-v0.2.3-macos-arm64.dmg" length="10" type="application/octet-stream"/></item><item><sparkle:version>10</sparkle:version><enclosure url="https://dl.modainnovation.com/modahub/v0.2.4/Moda-Hub-v0.2.4-macos-arm64.dmg" length="10" type="application/octet-stream"/></item></channel></rss>'
set_gate_remote 200 "$REMOTE_VALID_XML"
write_modahub_plist "$PLIST" "https://dl.modainnovation.com/modahub/appcast.xml" "$PUB_KEY_B64" "11" "0.2.5"

MODA_TEST_ALLOW_LOOPBACK_URL=1 bash "$GATE_SCRIPT" --mode release --r2-only --plist "$PLIST" --remote-appcast-url "$GATE_REMOTE_URL" >/dev/null 2>&1 && fail "accepted missing private key"
SPARKLE_PRIVATE_KEY="$ALT_PRIV_KEY_B64" MODA_TEST_ALLOW_LOOPBACK_URL=1 bash "$GATE_SCRIPT" --mode release --r2-only --plist "$PLIST" --remote-appcast-url "$GATE_REMOTE_URL" >/dev/null 2>&1 && fail "accepted mismatched key"
SPARKLE_PRIVATE_KEY="$PRIV_KEY_B64" MODA_TEST_ALLOW_LOOPBACK_URL=1 bash "$GATE_SCRIPT" --mode release --r2-only --plist "$PLIST" --remote-appcast-url "$GATE_REMOTE_URL" >/dev/null

for non_inc in 10 9; do
    write_modahub_plist "$PLIST" "https://dl.modainnovation.com/modahub/appcast.xml" "$PUB_KEY_B64" "$non_inc" "0.2.5"
    SPARKLE_PRIVATE_KEY="$PRIV_KEY_B64" MODA_TEST_ALLOW_LOOPBACK_URL=1 bash "$GATE_SCRIPT" --mode release --r2-only --plist "$PLIST" --remote-appcast-url "$GATE_REMOTE_URL" >/dev/null 2>&1 && fail "accepted non-inc $non_inc"
done

write_modahub_plist "$PLIST" "https://dl.modainnovation.com/modahub/appcast.xml" "$PUB_KEY_B64" "1" "0.1.0"
set_gate_remote 404 ""
SPARKLE_PRIVATE_KEY="$PRIV_KEY_B64" MODA_TEST_ALLOW_LOOPBACK_URL=1 bash "$GATE_SCRIPT" --mode release --r2-only --plist "$PLIST" --remote-appcast-url "$GATE_REMOTE_URL" >/dev/null 2>&1 && fail "allowed 404 without flag"
SPARKLE_PRIVATE_KEY="$PRIV_KEY_B64" MODA_TEST_ALLOW_LOOPBACK_URL=1 bash "$GATE_SCRIPT" --mode release --r2-only --allow-initial-release --plist "$PLIST" --remote-appcast-url "$GATE_REMOTE_URL" >/dev/null

for bad_remote in "500:err" "503:down" "403:denied" "200:" "200:<rss><broken" "200:<rss><channel></channel></rss>" "200:<rss><channel><item><title>x</title></item></channel></rss>"; do
    set_gate_remote "${bad_remote%%:*}" "${bad_remote#*:}"
    SPARKLE_PRIVATE_KEY="$PRIV_KEY_B64" MODA_TEST_ALLOW_LOOPBACK_URL=1 bash "$GATE_SCRIPT" --mode release --r2-only --allow-initial-release --plist "$PLIST" --remote-appcast-url "$GATE_REMOTE_URL" >/dev/null 2>&1 && fail "failed open on $bad_remote"
done
SPARKLE_PRIVATE_KEY="$PRIV_KEY_B64" MODA_TEST_ALLOW_LOOPBACK_URL=1 bash "$GATE_SCRIPT" --mode release --r2-only --allow-initial-release --plist "$PLIST" --remote-appcast-url "http://127.0.0.1:1/appcast.xml" >/dev/null 2>&1 && fail "failed open on network error"
pass "verify-self-update-gate.sh release mode enforces keypair, numeric increment, 404 initial-only, and fail-closed on 5xx/XML/network"

# --- Test 3: lib.sh + sign-and-package.sh modahub adaptation ---
MH_REPO="$TMP_DIR/modahub-repo"
mkdir -p "$MH_REPO/App" "$TMP_DIR/mh-unsigned/Moda Hub.app/Contents/MacOS" "$TMP_DIR/mh-unsigned/Moda Hub.app/Contents/Resources" "$TMP_DIR/extra-res/ModaKit_ModaDesign.bundle"
write_modahub_plist "$MH_REPO/App/Info.plist" "https://dl.modainnovation.com/modahub/appcast.xml" "$PUB_KEY_B64" "11" "0.2.5"
cp "$MH_REPO/App/Info.plist" "$TMP_DIR/mh-unsigned/Moda Hub.app/Contents/Info.plist"
printf 'int main(void){return 0;}\n' > "$TMP_DIR/mh.c"
cc -arch arm64 "$TMP_DIR/mh.c" -o "$TMP_DIR/mh-unsigned/Moda Hub.app/Contents/MacOS/ModaHub"
printf 'res' > "$TMP_DIR/extra-res/ModaKit_ModaDesign.bundle/data.txt"

(
    cd "$MH_REPO" || exit 1
    MODA_INFO_PLIST="App/Info.plist"
    # shellcheck source=lib.sh
    source "$LIB_SCRIPT"
    moda_load_config
    [[ "$MODA_APP_NAME" == "Moda Hub" && "$MODA_EXECUTABLE_NAME" == "ModaHub" && "$MODA_APP_SLUG" == "modahub" ]]
) || fail "lib.sh Moda Hub config mismatch"

SHIMS="$TMP_DIR/shims"
FAKE_SPARKLE="$TMP_DIR/fake-sparkle"
SIGN_LOG="$TMP_DIR/sign.log"
FAKE_KC="$TMP_DIR/fake.keychain-db"
mkdir -p "$SHIMS" "$FAKE_SPARKLE/Sparkle.framework" "$FAKE_SPARKLE/bin"
printf 'SPARKLE_LIC\n' > "$FAKE_SPARKLE/LICENSE"
printf 'official-sparkle\n' > "$FAKE_SPARKLE/Sparkle.framework/Sparkle"
: > "$FAKE_KC"

cat > "$SHIMS/codesign" <<'SHIM'
#!/bin/bash
printf 'codesign %s\n' "$*" >> "$SIGN_LOG"
SHIM
cat > "$SHIMS/hdiutil" <<'SHIM'
#!/bin/bash
printf 'hdiutil %s\n' "$*" >> "$SIGN_LOG"
if [[ "${1:-}" == "create" ]]; then
    printf 'fake-modahub-dmg-bytes' > "${@: -1}"
elif [[ "${1:-}" == "attach" ]]; then
    mp=""; prev=""
    for a in "$@"; do [[ "$prev" == "-mountpoint" ]] && mp="$a"; prev="$a"; done
    mkdir -p "$mp/Moda Hub.app/Contents"
    cp "$MOCK_MOUNT_PLIST" "$mp/Moda Hub.app/Contents/Info.plist"
fi
SHIM
cat > "$FAKE_SPARKLE/bin/sign_update" <<'SHIM'
#!/bin/bash
set -euo pipefail
verify=false; print_sig=false; key_file=""; args=()
while [[ $# -gt 0 ]]; do
    case "$1" in --verify) verify=true; shift ;; -p) print_sig=true; shift ;; -f) key_file=$2; shift 2 ;; *) args+=("$1"); shift ;; esac
done
if [[ "$verify" == true ]]; then
    if [[ ${#args[@]} -eq 2 ]]; then
        swift -e 'import Foundation; import CryptoKit
let seed = Data(base64Encoded: try String(contentsOfFile: CommandLine.arguments[1], encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))!
let pub = try Curve25519.Signing.PrivateKey(rawRepresentation: seed).publicKey
guard pub.isValidSignature(Data(base64Encoded: CommandLine.arguments[3])!, for: try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2]))) else { exit(1) }' "$key_file" "${args[0]}" "${args[1]}"
    else
        grep -q '<!-- sparkle-signatures:' "${args[0]}"
    fi
elif [[ "$print_sig" == true ]]; then
    swift -e 'import Foundation; import CryptoKit
let seed = Data(base64Encoded: try String(contentsOfFile: CommandLine.arguments[1], encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))!
print(try Curve25519.Signing.PrivateKey(rawRepresentation: seed).signature(for: try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2]))).base64EncodedString())' "$key_file" "${args[0]}"
else
    swift -e 'import Foundation; import CryptoKit
let seed = Data(base64Encoded: try String(contentsOfFile: CommandLine.arguments[1], encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))!
let u = URL(fileURLWithPath: CommandLine.arguments[2]); var d = try Data(contentsOf: u)
let s = try Curve25519.Signing.PrivateKey(rawRepresentation: seed).signature(for: d).base64EncodedString()
d.append(Data("<!-- sparkle-signatures:\nedSignature: \(s)\nlength: \(d.count)\n-->\n".utf8)); try d.write(to: u)' "$key_file" "${args[0]}"
fi
SHIM
chmod +x "$SHIMS/codesign" "$SHIMS/hdiutil" "$FAKE_SPARKLE/bin/sign_update"

PIN_SHA1="0123456789ABCDEF0123456789ABCDEF01234567"
MH_OUT="$TMP_DIR/mh-out"
: > "$SIGN_LOG"
(
    cd "$MH_REPO" || exit 1
    PATH="$SHIMS:$PATH" SIGN_LOG="$SIGN_LOG" MODA_INFO_PLIST="App/Info.plist" MODA_OUTPUT_DIR="$MH_OUT" \
    bash "$SIGN_SCRIPT" --unsigned-app "$TMP_DIR/mh-unsigned/Moda Hub.app" --sparkle-dir "$FAKE_SPARKLE" \
        --refresh-info-plist --keychain "$FAKE_KC" --pin-leaf-sha1 "$PIN_SHA1" \
        --dmg-name "Moda-Hub-v0.2.5-macos-arm64.dmg" --volname "Moda Hub" \
        --extra-resource "$TMP_DIR/extra-res/ModaKit_ModaDesign.bundle" --write-sha256 >/dev/null
)
[[ -f "$MH_OUT/Moda-Hub-v0.2.5-macos-arm64.dmg" && -f "$MH_OUT/Moda-Hub-v0.2.5-macos-arm64.dmg.sha256" ]] || fail "missing DMG or .sha256"
[[ -f "$MH_OUT/Moda Hub.app/Contents/Resources/ModaKit_ModaDesign.bundle/data.txt" ]] || fail "missing extra resource"
grep -Fq -- "-r=designated => identifier \"com.modainnovation.modahub\" and certificate leaf = H\"${PIN_SHA1}\"" "$SIGN_LOG" || fail "missing -r DR"
grep -Fq -- "codesign --verify --strict -R=identifier \"com.modainnovation.modahub\" and certificate leaf = H\"${PIN_SHA1}\"" "$SIGN_LOG" || fail "missing -R verify"
grep -E '^codesign --force .*Sparkle\.framework' "$SIGN_LOG" && fail "Sparkle.framework must never be re-signed"
(cd "$MH_REPO" && PATH="$SHIMS:$PATH" MODA_INFO_PLIST="App/Info.plist" MODA_OUTPUT_DIR="$MH_OUT" \
    bash "$SIGN_SCRIPT" --unsigned-app "$TMP_DIR/mh-unsigned/Moda Hub.app" --sparkle-dir "$FAKE_SPARKLE" --sign-identity "-") >/dev/null 2>&1 && fail "accepted ad-hoc '-'"
pass "sign-and-package.sh supports Moda Hub spaces/CFBundleExecutable, -r DR + -R verify, preserves Sparkle, custom DMG & .sha256"

# --- Test 4: appcast.sh --r2-only ---
APPCAST_OUT=$(
    cd "$MH_REPO" || exit 1
    PATH="$SHIMS:$PATH" SIGN_LOG="$SIGN_LOG" MOCK_MOUNT_PLIST="$MH_REPO/App/Info.plist" \
    MODA_INFO_PLIST="App/Info.plist" MODA_OUTPUT_DIR="$MH_OUT" MODA_R2_APP_SLUG="modahub" \
    bash "$APPCAST_SCRIPT" --r2-only --dmg "$MH_OUT/Moda-Hub-v0.2.5-macos-arm64.dmg" --tag v0.2.5 --key "$PRIV_KEY_FILE" --sparkle-dir "$FAKE_SPARKLE"
)
[[ "$APPCAST_OUT" == "$MH_OUT/appcast.xml" && -f "$APPCAST_OUT" ]] || fail "missing R2 appcast.xml"
[[ "$(xmllint --nonet --xpath 'string(/rss/channel/item[1]/enclosure/@url)' "$APPCAST_OUT")" == "https://dl.modainnovation.com/modahub/v0.2.5/Moda-Hub-v0.2.5-macos-arm64.dmg" ]] || fail "enclosure URL mismatch"
grep -q '<!-- sparkle-signatures:' "$APPCAST_OUT" || fail "missing feed EdDSA signature"
grep -qi 'github\.com' "$APPCAST_OUT" && fail "leaked github.com URL"
write_modahub_plist "$MH_REPO/App/Info-gh.plist" "https://github.com/ModaInnovation/modahub/releases/latest/download/appcast.xml" "$PUB_KEY_B64" "11" "0.2.5"
(cd "$MH_REPO" && PATH="$SHIMS:$PATH" SIGN_LOG="$SIGN_LOG" MOCK_MOUNT_PLIST="$MH_REPO/App/Info-gh.plist" MODA_INFO_PLIST="App/Info-gh.plist" MODA_OUTPUT_DIR="$MH_OUT" \
    bash "$APPCAST_SCRIPT" --r2-only --dmg "$MH_OUT/Moda-Hub-v0.2.5-macos-arm64.dmg" --tag v0.2.5 --key "$PRIV_KEY_FILE" --sparkle-dir "$FAKE_SPARKLE") >/dev/null 2>&1 && fail "accepted GitHub SUFeedURL"
(cd "$MH_REPO" && PATH="$SHIMS:$PATH" SIGN_LOG="$SIGN_LOG" MOCK_MOUNT_PLIST="$MH_REPO/App/Info.plist" MODA_INFO_PLIST="App/Info.plist" MODA_OUTPUT_DIR="$MH_OUT" \
    bash "$APPCAST_SCRIPT" --r2-only --dmg "$MH_OUT/Moda-Hub-v0.2.5-macos-arm64.dmg" --tag v0.2.5 --key "$ALT_PRIV_KEY_FILE" --sparkle-dir "$FAKE_SPARKLE") >/dev/null 2>&1 && fail "accepted mismatched key"
pass "appcast.sh --r2-only generates signed R2-only appcast with zero GitHub URLs"

# --- Test 5: upload-r2-release.sh --r2-only --verify-public ---
ACCOUNT_ID="0123456789abcdef0123456789abcdef"
MOCK_API="http://127.0.0.1:${MOCK_PORT}/client/v4"
MOCK_PUB="http://127.0.0.1:${MOCK_PORT}/pub"

sed '/<!-- sparkle-signatures:/,$d' "$APPCAST_OUT" > "$TMP_DIR/unsigned-r2.xml"
sed 's|https://dl.modainnovation.com/modahub/v0.2.5/|https://github.com/ModaInnovation/modahub/releases/download/v0.2.5/|' "$APPCAST_OUT" > "$TMP_DIR/gh-signed.xml"
for bad_ac in "$TMP_DIR/unsigned-r2.xml" "$TMP_DIR/gh-signed.xml"; do
    bash "$UPLOAD_SCRIPT" --r2-only --slug modahub --tag v0.2.5 --dmg "$MH_OUT/Moda-Hub-v0.2.5-macos-arm64.dmg" --appcast "$bad_ac" --dry-run >/dev/null 2>&1 && fail "accepted bad appcast $bad_ac"
done

: > "$MOCK_LOG"
MODA_R2_TEST_ALLOW_LOOPBACK_API=1 MODA_R2_TEST_PUBLIC_BASE_URL="$MOCK_PUB" R2_VERIFY_ATTEMPTS=2 R2_VERIFY_DELAY_SECONDS=0 \
CLOUDFLARE_ACCOUNT_ID="$ACCOUNT_ID" CLOUDFLARE_R2_API_TOKEN="tok_direct" \
bash "$UPLOAD_SCRIPT" --r2-only --no-overwrite-immutable --api-base-url "$MOCK_API" --slug modahub --tag v0.2.5 \
    --dmg "$MH_OUT/Moda-Hub-v0.2.5-macos-arm64.dmg" --appcast "$APPCAST_OUT" >/dev/null

python3 - "$MOCK_LOG" <<'PY'
import json, sys
reqs = [(r["method"], r["path"]) for r in (json.loads(l) for l in open(sys.argv[1]) if l.strip())]
base = "/client/v4/accounts/0123456789abcdef0123456789abcdef/r2/buckets/moda-releases/objects"
expected = [
    ("HEAD", "/pub/modahub/v0.2.5/Moda-Hub-v0.2.5-macos-arm64.dmg"),
    ("HEAD", "/pub/modahub/v0.2.5/Moda-Hub-v0.2.5-macos-arm64.dmg.sha256"),
    ("PUT", f"{base}/modahub/v0.2.5/Moda-Hub-v0.2.5-macos-arm64.dmg"),
    ("PUT", f"{base}/modahub/v0.2.5/Moda-Hub-v0.2.5-macos-arm64.dmg.sha256"),
    ("HEAD", "/pub/modahub/v0.2.5/Moda-Hub-v0.2.5-macos-arm64.dmg"),
    ("GET", "/pub/modahub/v0.2.5/Moda-Hub-v0.2.5-macos-arm64.dmg.sha256"),
    ("PUT", f"{base}/modahub/appcast.xml"),
    ("GET", "/pub/modahub/appcast.xml"),
    ("PUT", f"{base}/modahub/latest.json"),
    ("GET", "/pub/modahub/latest.json"),
]
assert reqs == expected, f"unexpected sequence: {reqs}"
PY

MODA_R2_TEST_ALLOW_LOOPBACK_API=1 MODA_R2_TEST_PUBLIC_BASE_URL="$MOCK_PUB" CLOUDFLARE_ACCOUNT_ID="$ACCOUNT_ID" CLOUDFLARE_R2_API_TOKEN="tok_direct" \
bash "$UPLOAD_SCRIPT" --r2-only --no-overwrite-immutable --api-base-url "$MOCK_API" --slug modahub --tag v0.2.5 \
    --dmg "$MH_OUT/Moda-Hub-v0.2.5-macos-arm64.dmg" --appcast "$APPCAST_OUT" >/dev/null 2>&1 && fail "allowed overwriting immutable DMG"

# Public DMG 500 aborts before appcast/latest; public appcast 500 aborts before latest
for ov_key in "modahub/v0.2.5/Moda-Hub-v0.2.5-macos-arm64.dmg" "modahub/appcast.xml"; do
    python3 -c 'import json,sys; st=json.load(open(sys.argv[1])); st["pub_overrides"]={sys.argv[2]:{"status":500,"body":"err"}}; json.dump(st,open(sys.argv[1],"w"))' "$MOCK_STATE" "$ov_key"
    : > "$MOCK_LOG"
    MODA_R2_TEST_ALLOW_LOOPBACK_API=1 MODA_R2_TEST_PUBLIC_BASE_URL="$MOCK_PUB" R2_VERIFY_ATTEMPTS=2 R2_VERIFY_DELAY_SECONDS=0 \
    CLOUDFLARE_ACCOUNT_ID="$ACCOUNT_ID" CLOUDFLARE_R2_API_TOKEN="tok_direct" \
    bash "$UPLOAD_SCRIPT" --r2-only --api-base-url "$MOCK_API" --slug modahub --tag v0.2.5 \
        --dmg "$MH_OUT/Moda-Hub-v0.2.5-macos-arm64.dmg" --appcast "$APPCAST_OUT" >/dev/null 2>&1 && fail "should fail on public 500 for $ov_key"
    grep -q 'latest\.json' "$MOCK_LOG" && fail "touched latest.json after $ov_key verify failed"
done

SKIP_OUT=$(bash "$UPLOAD_SCRIPT" --r2-only --skip-latest --slug modahub --tag v0.2.5 --dmg "$MH_OUT/Moda-Hub-v0.2.5-macos-arm64.dmg" --appcast "$APPCAST_OUT" --dry-run)
grep -q 'PUT .*latest\.json' <<< "$SKIP_OUT" && fail "--skip-latest planned latest.json"
pass "upload-r2-release.sh --r2-only enforces signed R2 appcast, atomic order, public HTTP 200 verification, immutability, and --skip-latest"

# --- Test 6: prepare-signing.sh .p12 mode + SHA-256 fingerprint pinning ---
P12_DIR="$TMP_DIR/p12-test"
mkdir -p "$P12_DIR"
openssl req -new -x509 -newkey rsa:2048 -nodes -sha256 -days 1 -subj "/CN=Moda Hub Test Signing" \
    -addext 'basicConstraints=critical,CA:FALSE' -addext 'keyUsage=critical,digitalSignature' \
    -addext 'extendedKeyUsage=critical,codeSigning' -keyout "$P12_DIR/k.pem" -out "$P12_DIR/c.pem" 2>/dev/null
openssl pkcs12 -export -name "Moda Hub Test Signing" -in "$P12_DIR/c.pem" -inkey "$P12_DIR/k.pem" \
    -out "$P12_DIR/id.p12" -passout pass:testpass 2>/dev/null
P12_B64=$(base64 < "$P12_DIR/id.p12" | tr -d '\n')
P12_SHA256=$(openssl x509 -in "$P12_DIR/c.pem" -noout -fingerprint -sha256 | cut -d= -f2 | tr -d ':')
P12_SHA1=$(openssl x509 -in "$P12_DIR/c.pem" -noout -fingerprint -sha1 | cut -d= -f2 | tr -d ':')
if (cd "$MH_REPO" && MODA_INFO_PLIST="App/Info.plist" MODA_SIGNING_DIR="$P12_DIR/bad" \
    APPLE_CERTIFICATE_P12_BASE64="$P12_B64" APPLE_CERTIFICATE_PASSWORD="testpass" \
    SPARKLE_PRIVATE_KEY="$PRIV_KEY_B64" MODA_SIGNING_CERT_SHA256="0000000000000000000000000000000000000000000000000000000000000000" \
    bash "$ROOT_DIR/scripts/macos/prepare-signing.sh") >/dev/null 2>&1; then
    fail "prepare-signing.sh .p12 mode accepted mismatched SHA-256"
fi
(cd "$MH_REPO" && MODA_INFO_PLIST="App/Info.plist" MODA_SIGNING_DIR="$P12_DIR/ok" \
    APPLE_CERTIFICATE_P12_BASE64="$P12_B64" APPLE_CERTIFICATE_PASSWORD="testpass" \
    SPARKLE_PRIVATE_KEY="$PRIV_KEY_B64" MODA_SIGNING_CERT_SHA256="$P12_SHA256" \
    bash "$ROOT_DIR/scripts/macos/prepare-signing.sh") >/dev/null
[[ "$(cat "$P12_DIR/ok/identity.sha1")" == "$P12_SHA1" && -s "$P12_DIR/ok/cert.pem" && -s "$P12_DIR/ok/sparkle.ed25519" && ! -e "$P12_DIR/ok/identity.p12" ]] \
    || fail "prepare-signing.sh .p12 mode output mismatch"
security delete-keychain "$P12_DIR/ok/Moda Hub.keychain-db" >/dev/null 2>&1 || true
security delete-keychain "$P12_DIR/bad/Moda Hub.keychain-db" >/dev/null 2>&1 || true
pass "prepare-signing.sh .p12 mode pins SHA-256, extracts SHA-1/cert.pem, and cleans up .p12"

echo "ALL SELF-UPDATE SHARED TESTS PASSED"
