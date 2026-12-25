#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
LIB_SCRIPT="$ROOT_DIR/scripts/macos/lib.sh"
GATE_SCRIPT="$ROOT_DIR/scripts/macos/verify-self-update-gate.sh"
PREPARE_SCRIPT="$ROOT_DIR/scripts/macos/prepare-signing.sh"
RUNNER_SCRIPT="$ROOT_DIR/scripts/macos/runner-signing.sh"
SIGN_SCRIPT="$ROOT_DIR/scripts/macos/sign-and-package.sh"
APPCAST_SCRIPT="$ROOT_DIR/scripts/macos/appcast.sh"
UPLOAD_SCRIPT="$ROOT_DIR/scripts/macos/upload-r2-release.sh"

TMP_DIR=$(mktemp -d)
TEMP_KEYCHAINS=()
ORIG_KEYCHAINS=()
KEYCHAINS_MODIFIED=false
cleanup() {
    if [[ -n "${MOCK_PID:-}" ]]; then kill "$MOCK_PID" 2>/dev/null || true; wait "$MOCK_PID" 2>/dev/null || true; fi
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

sign_feed_xml() {
    swift -e 'import Foundation; import CryptoKit
let seed = Data(base64Encoded: try String(contentsOfFile: CommandLine.arguments[1], encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))!
let key = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2]))
let sig = try key.signature(for: data).base64EncodedString()
var out = data
out.append(Data("<!-- sparkle-signatures:\nedSignature: \(sig)\nlength: \(data.count)\n-->\n".utf8))
try out.write(to: URL(fileURLWithPath: CommandLine.arguments[3]))' "$1" "$2" "$3"
}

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

# --- Test 1: verify-self-update-gate.sh PR mode (Sparkle keys, types, placeholders, extended GitHub domains) ---
PLIST="$TMP_DIR/Info.plist"
write_modahub_plist "$PLIST"
bash "$GATE_SCRIPT" --mode pr --r2-only --plist "$PLIST" --expected-tag v0.2.5 \
    --expected-feed-url "https://dl.modainnovation.com/modahub/appcast.xml" >/dev/null

# --expected-tag and --expected-feed-url mismatches
bash "$GATE_SCRIPT" --mode pr --r2-only --plist "$PLIST" --expected-tag v0.2.6 >/dev/null 2>&1 && fail "accepted mismatched --expected-tag"
bash "$GATE_SCRIPT" --mode pr --r2-only --plist "$PLIST" --expected-feed-url "https://dl.modainnovation.com/other/appcast.xml" >/dev/null 2>&1 && fail "accepted mismatched --expected-feed-url"

for req_key in SUFeedURL SUPublicEDKey SURequireSignedFeed SURequireFeedBundleIdentifier \
    SUVerifyUpdateBeforeExtraction SUEnableAutomaticChecks SUScheduledCheckInterval \
    SUAllowsAutomaticUpdates SUEnableSystemProfiling; do
    BAD_PLIST="$TMP_DIR/missing-${req_key}.plist"
    write_modahub_plist "$BAD_PLIST"
    plutil -remove "$req_key" "$BAD_PLIST"
    bash "$GATE_SCRIPT" --mode pr --r2-only --plist "$BAD_PLIST" >/dev/null 2>&1 && fail "accepted missing $req_key"
done

# shellcheck disable=SC2016
for mut_case in \
    "SURequireSignedFeed:bool:false" "SURequireSignedFeed:string:true" \
    "SURequireSignedFeed:integer:1" "SURequireSignedFeed:string:1" \
    "SUAllowsAutomaticUpdates:bool:true" "SUAllowsAutomaticUpdates:integer:0" "SUAllowsAutomaticUpdates:string:0" \
    "SUEnableSystemProfiling:bool:true" "SUEnableSystemProfiling:integer:0" "SUEnableSystemProfiling:string:0" \
    "SUScheduledCheckInterval:integer:0" "SUScheduledCheckInterval:bool:true" \
    "SUPublicEDKey:string:not-base64!!!" "SUPublicEDKey:string:MTIzNDU2Nzg5MDEyMzQ1Ng==" \
    "CFBundleVersion:string:0" "CFBundleVersion:string:01" "CFBundleVersion:string:1.2" \
    'CFBundleShortVersionString:string:$(MARKETING_VERSION)' \
    'CFBundleShortVersionString:string:${APP_VER}' \
    "CFBundleShortVersionString:string:1.0..0" "CFBundleShortVersionString:string:bad" \
    'CFBundleName:string:$(PRODUCT_NAME)'; do
    IFS=':' read -r k t v <<< "$mut_case"
    BAD_PLIST="$TMP_DIR/mut.plist"
    write_modahub_plist "$BAD_PLIST"
    plutil -replace "$k" "-${t}" "$v" "$BAD_PLIST"
    bash "$GATE_SCRIPT" --mode pr --r2-only --plist "$BAD_PLIST" >/dev/null 2>&1 && fail "accepted mutation $mut_case"
done

# shellcheck disable=SC2016
for bad_feed in \
    "http://dl.modainnovation.com/modahub/appcast.xml" \
    "https://localhost/appcast.xml" \
    'https://dl.modainnovation.com/$(APP)/appcast.xml' \
    'https://dl.modainnovation.com/${APP}/appcast.xml' \
    "https://user@dl.modainnovation.com/modahub/appcast.xml" \
    "https://github.com/ModaInnovation/modahub/releases/latest/download/appcast.xml" \
    "https://api.github.com/repos/ModaInnovation/modahub/releases/latest" \
    "https://objects.githubusercontent.com/modahub/appcast.xml" \
    "https://modainnovation.github.io/modahub/appcast.xml" \
    "https://cdn.githubassets.com/modahub/appcast.xml" \
    "https://preview.github.dev/modahub/appcast.xml" \
    "https://hook.githubapp.com/modahub/appcast.xml"; do
    write_modahub_plist "$TMP_DIR/bad-feed.plist" "$bad_feed"
    bash "$GATE_SCRIPT" --mode pr --r2-only --plist "$TMP_DIR/bad-feed.plist" >/dev/null 2>&1 && fail "accepted feed $bad_feed"
done
pass "verify-self-update-gate.sh PR mode validates Sparkle keys, bool/int/str types, placeholders, multi-label host, and extended GitHub domains"

# --- Test 2: verify-self-update-gate.sh Release mode (keypair, remote 200/404/5xx/non-UTF-8/bundleID/redirect) ---
MOCK_STATE="$TMP_DIR/mock-state.json"
MOCK_LOG="$TMP_DIR/mock-http.jsonl"
PORT_FILE="$TMP_DIR/mock.port"
printf '{"appcast_status":200,"appcast_body_b64":"","r2_objects":{},"pub_overrides":{},"pub_seq":{}}\n' > "$MOCK_STATE"

python3 - "$MOCK_STATE" "$MOCK_LOG" "$PORT_FILE" <<'PY' &
import base64, json, os, socketserver, sys, urllib.parse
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
        if self.path.startswith("/internal/r2/"):
            key = urllib.parse.unquote(self.path[len("/internal/r2/"):])
            st["r2_objects"][key] = body.decode("latin1")
            json.dump(st, open(state_path, "w"))
            p = json.dumps({"ok": True, "key": key, "size": n, "etag": "pe1"}).encode()
            self.send_response(200); self.send_header("Content-Type", "application/json"); self.send_header("Content-Length", str(len(p))); self.end_headers(); self.wfile.write(p)
            return
        if "/objects/" in self.path:
            st["r2_objects"][urllib.parse.unquote(self.path.split("/objects/", 1)[1])] = body.decode("latin1")
            json.dump(st, open(state_path, "w"))
        p = json.dumps({"success": True, "result": {"etag": "e1", "size": n}}).encode()
        self.send_response(200); self.send_header("Content-Type", "application/json"); self.send_header("Content-Length", str(len(p))); self.end_headers(); self.wfile.write(p)
    def _pub(self, head_only):
        self._log("HEAD" if head_only else "GET")
        st = json.load(open(state_path))
        if self.path == "/gate/appcast.xml":
            b = base64.b64decode(st.get("appcast_body_b64", ""))
            self.send_response(int(st.get("appcast_status", 200))); self.send_header("Content-Length", str(len(b))); self.end_headers()
            if not head_only: self.wfile.write(b)
            return
        if self.path.startswith("/pub/"):
            k = urllib.parse.unquote(self.path[5:])
            seq = st.get("pub_seq", {}).get(k)
            if seq:
                ov = seq.pop(0)
                st["pub_seq"][k] = seq
                json.dump(st, open(state_path, "w"))
                b = ov.get("body", "").encode("utf-8")
                self.send_response(int(ov.get("status", 200))); self.send_header("Content-Length", str(ov.get("content_length", len(b)))); self.end_headers()
                if not head_only: self.wfile.write(b)
                return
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

class LocalThreadingHTTPServer(ThreadingHTTPServer):
    def server_bind(self):
        socketserver.TCPServer.server_bind(self)
        self.server_name = "127.0.0.1"
        self.server_port = self.server_address[1]

srv = LocalThreadingHTTPServer(("127.0.0.1", 0), Handler)
tmp_port_path = port_path + ".tmp"
with open(tmp_port_path, "w", encoding="utf-8") as fh:
    fh.write(str(srv.server_address[1]))
os.replace(tmp_port_path, port_path)
srv.serve_forever()
PY
MOCK_PID=$!
for _ in $(seq 1 100); do [[ -s "$PORT_FILE" ]] && break; sleep 0.1; done
[[ -s "$PORT_FILE" ]] || fail "mock HTTP server failed to write port file"
MOCK_PORT=$(cat "$PORT_FILE")
GATE_REMOTE_URL="http://127.0.0.1:${MOCK_PORT}/gate/appcast.xml"

set_gate_remote() {
    python3 -c 'import base64,json,sys; st=json.load(open(sys.argv[1])); st["appcast_status"]=int(sys.argv[2]); st["appcast_body_b64"]=base64.b64encode(sys.argv[3].encode("utf-8")).decode(); json.dump(st,open(sys.argv[1],"w"))' "$MOCK_STATE" "$1" "$2"
}

REMOTE_VALID_XML='<?xml version="1.0" encoding="utf-8"?><rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><title>Moda Hub</title><sparkle:bundleIdentifier>com.modainnovation.modahub</sparkle:bundleIdentifier><item><sparkle:version>5</sparkle:version><enclosure url="https://dl.modainnovation.com/modahub/v0.2.3/Moda-Hub-v0.2.3-macos-arm64.dmg" length="10" type="application/octet-stream"/></item><item><sparkle:version>10</sparkle:version><enclosure url="https://dl.modainnovation.com/modahub/v0.2.4/Moda-Hub-v0.2.4-macos-arm64.dmg" length="10" type="application/octet-stream"/></item></channel></rss>'
set_gate_remote 200 "$REMOTE_VALID_XML"
write_modahub_plist "$PLIST" "https://dl.modainnovation.com/modahub/appcast.xml" "$PUB_KEY_B64" "11" "0.2.5"

MODA_TEST_ALLOW_LOOPBACK_URL=1 bash "$GATE_SCRIPT" --mode release --r2-only --plist "$PLIST" --remote-appcast-url "$GATE_REMOTE_URL" >/dev/null 2>&1 && fail "accepted missing private key"
SPARKLE_PRIVATE_KEY="$ALT_PRIV_KEY_B64" MODA_TEST_ALLOW_LOOPBACK_URL=1 bash "$GATE_SCRIPT" --mode release --r2-only --plist "$PLIST" --remote-appcast-url "$GATE_REMOTE_URL" >/dev/null 2>&1 && fail "accepted mismatched key"
SPARKLE_PRIVATE_KEY="not-base64!!!" MODA_TEST_ALLOW_LOOPBACK_URL=1 bash "$GATE_SCRIPT" --mode release --r2-only --plist "$PLIST" --remote-appcast-url "$GATE_REMOTE_URL" >/dev/null 2>&1 && fail "accepted malformed key"
SPARKLE_PRIVATE_KEY="MTIzNDU2Nzg5MDEyMzQ1Ng==" MODA_TEST_ALLOW_LOOPBACK_URL=1 bash "$GATE_SCRIPT" --mode release --r2-only --plist "$PLIST" --remote-appcast-url "$GATE_REMOTE_URL" >/dev/null 2>&1 && fail "accepted 16-byte key"
SPARKLE_PRIVATE_KEY="$PRIV_KEY_B64" MODA_TEST_ALLOW_LOOPBACK_URL=1 bash "$GATE_SCRIPT" --mode release --r2-only --plist "$PLIST" --remote-appcast-url "$GATE_REMOTE_URL" >/dev/null

# target_remote_url userinfo / GitHub domain rejected before curl
SPARKLE_PRIVATE_KEY="$PRIV_KEY_B64" bash "$GATE_SCRIPT" --mode release --r2-only --plist "$PLIST" --remote-appcast-url "https://user@dl.modainnovation.com/modahub/appcast.xml" >/dev/null 2>&1 && fail "accepted userinfo remote url"

# Redirect landing on GitHub domain or HTTP must be rejected (H1)
REDIR_SHIM="$TMP_DIR/redir-curl-shim"
mkdir -p "$REDIR_SHIM"
cat > "$REDIR_SHIM/curl" <<'SHIM'
#!/bin/bash
out=""
prev=""
for a in "$@"; do [[ "$prev" == "-o" ]] && out="$a"; prev="$a"; done
printf '%s' "$MOCK_XML_BODY" > "$out"
printf '200\t%s' "$MOCK_EFF_URL"
SHIM
chmod +x "$REDIR_SHIM/curl"
for bad_eff in "https://objects.githubusercontent.com/modahub/appcast.xml" "https://foo.github.io/appcast.xml" "http://dl.modainnovation.com/modahub/appcast.xml"; do
    PATH="$REDIR_SHIM:$PATH" MOCK_XML_BODY="$REMOTE_VALID_XML" MOCK_EFF_URL="$bad_eff" SPARKLE_PRIVATE_KEY="$PRIV_KEY_B64" \
        bash "$GATE_SCRIPT" --mode release --r2-only --plist "$PLIST" >/dev/null 2>&1 && fail "accepted bad redirect url_effective: $bad_eff"
done

for non_inc in 10 9; do
    write_modahub_plist "$PLIST" "https://dl.modainnovation.com/modahub/appcast.xml" "$PUB_KEY_B64" "$non_inc" "0.2.5"
    SPARKLE_PRIVATE_KEY="$PRIV_KEY_B64" MODA_TEST_ALLOW_LOOPBACK_URL=1 bash "$GATE_SCRIPT" --mode release --r2-only --plist "$PLIST" --remote-appcast-url "$GATE_REMOTE_URL" >/dev/null 2>&1 && fail "accepted non-inc $non_inc"
done

# Missing or mismatched bundleIdentifier and non-UTF-8 remote response (L4)
write_modahub_plist "$PLIST" "https://dl.modainnovation.com/modahub/appcast.xml" "$PUB_KEY_B64" "11" "0.2.5"
for bad_bid_xml in \
    '<?xml version="1.0" encoding="utf-8"?><rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><item><sparkle:version>1</sparkle:version></item></channel></rss>' \
    '<?xml version="1.0" encoding="utf-8"?><rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><sparkle:bundleIdentifier>com.other.app</sparkle:bundleIdentifier><item><sparkle:version>1</sparkle:version></item></channel></rss>'; do
    set_gate_remote 200 "$bad_bid_xml"
    SPARKLE_PRIVATE_KEY="$PRIV_KEY_B64" MODA_TEST_ALLOW_LOOPBACK_URL=1 bash "$GATE_SCRIPT" --mode release --r2-only --plist "$PLIST" --remote-appcast-url "$GATE_REMOTE_URL" >/dev/null 2>&1 && fail "accepted bad bundleIdentifier xml"
done
python3 -c 'import base64,json,sys; st=json.load(open(sys.argv[1])); st["appcast_status"]=200; st["appcast_body_b64"]=base64.b64encode(b"\xff\xfe\x00invalid").decode(); json.dump(st,open(sys.argv[1],"w"))' "$MOCK_STATE"
SPARKLE_PRIVATE_KEY="$PRIV_KEY_B64" MODA_TEST_ALLOW_LOOPBACK_URL=1 bash "$GATE_SCRIPT" --mode release --r2-only --allow-initial-release --plist "$PLIST" --remote-appcast-url "$GATE_REMOTE_URL" >/dev/null 2>&1 && fail "accepted non-UTF-8 remote appcast"

write_modahub_plist "$PLIST" "https://dl.modainnovation.com/modahub/appcast.xml" "$PUB_KEY_B64" "1" "0.1.0"
set_gate_remote 404 ""
SPARKLE_PRIVATE_KEY="$PRIV_KEY_B64" MODA_TEST_ALLOW_LOOPBACK_URL=1 bash "$GATE_SCRIPT" --mode release --r2-only --plist "$PLIST" --remote-appcast-url "$GATE_REMOTE_URL" >/dev/null 2>&1 && fail "allowed 404 without flag"
SPARKLE_PRIVATE_KEY="$PRIV_KEY_B64" MODA_TEST_ALLOW_LOOPBACK_URL=1 bash "$GATE_SCRIPT" --mode release --r2-only --allow-initial-release --plist "$PLIST" --remote-appcast-url "$GATE_REMOTE_URL" >/dev/null

for bad_remote in "500:err" "503:down" "403:denied" "200:" "200:<rss><broken" "200:<rss><channel></channel></rss>" "200:<rss><channel><sparkle:bundleIdentifier>com.modainnovation.modahub</sparkle:bundleIdentifier><item><title>x</title></item></channel></rss>"; do
    set_gate_remote "${bad_remote%%:*}" "${bad_remote#*:}"
    SPARKLE_PRIVATE_KEY="$PRIV_KEY_B64" MODA_TEST_ALLOW_LOOPBACK_URL=1 bash "$GATE_SCRIPT" --mode release --r2-only --allow-initial-release --plist "$PLIST" --remote-appcast-url "$GATE_REMOTE_URL" >/dev/null 2>&1 && fail "failed open on $bad_remote"
done
SPARKLE_PRIVATE_KEY="$PRIV_KEY_B64" MODA_TEST_ALLOW_LOOPBACK_URL=1 bash "$GATE_SCRIPT" --mode release --r2-only --allow-initial-release --plist "$PLIST" --remote-appcast-url "http://127.0.0.1:1/appcast.xml" >/dev/null 2>&1 && fail "failed open on network error"
pass "verify-self-update-gate.sh release mode enforces keypair, redirects, bundleId, UTF-8, numeric increment, 404 initial-only, and fail-closed"

# --- Test 3: lib.sh + sign-and-package.sh structured argv shim + L3 extra-resource symlink guard ---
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
SIGN_JSONL="$TMP_DIR/sign.jsonl"
FAKE_KC="$TMP_DIR/fake.keychain-db"
mkdir -p "$SHIMS" "$FAKE_SPARKLE/Sparkle.framework" "$FAKE_SPARKLE/bin"
printf 'SPARKLE_LIC\n' > "$FAKE_SPARKLE/LICENSE"
printf 'official-sparkle\n' > "$FAKE_SPARKLE/Sparkle.framework/Sparkle"
: > "$FAKE_KC"

cat > "$SHIMS/codesign" <<'SHIM'
#!/bin/bash
python3 -c 'import json,sys; print(json.dumps(sys.argv[1:]))' codesign "$@" >> "$SIGN_JSONL"
SHIM
cat > "$SHIMS/hdiutil" <<'SHIM'
#!/bin/bash
python3 -c 'import json,sys; print(json.dumps(sys.argv[1:]))' hdiutil "$@" >> "$SIGN_JSONL"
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
: > "$SIGN_JSONL"
(
    cd "$MH_REPO" || exit 1
    PATH="$SHIMS:$PATH" SIGN_JSONL="$SIGN_JSONL" MODA_INFO_PLIST="App/Info.plist" MODA_OUTPUT_DIR="$MH_OUT" \
    bash "$SIGN_SCRIPT" --unsigned-app "$TMP_DIR/mh-unsigned/Moda Hub.app" --sparkle-dir "$FAKE_SPARKLE" \
        --refresh-info-plist --keychain "$FAKE_KC" --pin-leaf-sha1 "$PIN_SHA1" \
        --dmg-name "Moda-Hub-v0.2.5-macos-arm64.dmg" --volname "Moda Hub" \
        --extra-resource "$TMP_DIR/extra-res/ModaKit_ModaDesign.bundle" --write-sha256 >/dev/null
)
[[ -f "$MH_OUT/Moda-Hub-v0.2.5-macos-arm64.dmg" && -f "$MH_OUT/Moda-Hub-v0.2.5-macos-arm64.dmg.sha256" ]] || fail "missing DMG or .sha256"
[[ -f "$MH_OUT/Moda Hub.app/Contents/Resources/ModaKit_ModaDesign.bundle/data.txt" ]] || fail "missing extra resource"

python3 - "$SIGN_JSONL" "$PIN_SHA1" <<'PY'
import json, sys
calls = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
sha1 = sys.argv[2]
req = f'identifier "com.modainnovation.modahub" and certificate leaf = H"{sha1}"'
sign_calls = [c for c in calls if c[0] == "codesign" and "--force" in c]
assert len(sign_calls) == 1, sign_calls
assert f"-r=designated => {req}" in sign_calls[0], sign_calls[0]
assert sign_calls[0][-1].endswith("/Moda Hub.app"), sign_calls[0]
assert not any("Sparkle.framework" in arg for arg in sign_calls[0]), sign_calls[0]
verify_r = [c for c in calls if c[0] == "codesign" and f"-R={req}" in c]
assert len(verify_r) == 1 and verify_r[0][-1].endswith("/Moda Hub.app"), verify_r
hdi_create = [c for c in calls if c[:2] == ["hdiutil", "create"]]
assert len(hdi_create) == 1, hdi_create
vi = hdi_create[0].index("-volname")
assert hdi_create[0][vi + 1] == "Moda Hub", hdi_create[0]
PY

# Ad-hoc '-' and escaping symlink inside --extra-resource must fail (L3)
(cd "$MH_REPO" && PATH="$SHIMS:$PATH" MODA_INFO_PLIST="App/Info.plist" MODA_OUTPUT_DIR="$MH_OUT" \
    bash "$SIGN_SCRIPT" --unsigned-app "$TMP_DIR/mh-unsigned/Moda Hub.app" --sparkle-dir "$FAKE_SPARKLE" --sign-identity "-") >/dev/null 2>&1 && fail "accepted ad-hoc '-'"
mkdir -p "$TMP_DIR/bad-extra/Evil.bundle"
ln -s /etc/hosts "$TMP_DIR/bad-extra/Evil.bundle/escape"
(cd "$MH_REPO" && PATH="$SHIMS:$PATH" SIGN_JSONL="$SIGN_JSONL" MODA_INFO_PLIST="App/Info.plist" MODA_OUTPUT_DIR="$MH_OUT" \
    bash "$SIGN_SCRIPT" --unsigned-app "$TMP_DIR/mh-unsigned/Moda Hub.app" --sparkle-dir "$FAKE_SPARKLE" --keychain "$FAKE_KC" --pin-leaf-sha1 "$PIN_SHA1" \
    --extra-resource "$TMP_DIR/bad-extra/Evil.bundle") >/dev/null 2>&1 && fail "accepted escaping symlink inside --extra-resource"
pass "sign-and-package.sh preserves intact space argv, -r DR + -R verify, Sparkle non-resign, and blocks extra-resource symlink escape"

# --- Test 4: appcast.sh --r2-only ---
APPCAST_OUT=$(
    cd "$MH_REPO" || exit 1
    PATH="$SHIMS:$PATH" SIGN_JSONL="$SIGN_JSONL" MOCK_MOUNT_PLIST="$MH_REPO/App/Info.plist" \
    MODA_INFO_PLIST="App/Info.plist" MODA_OUTPUT_DIR="$MH_OUT" MODA_R2_APP_SLUG="modahub" \
    bash "$APPCAST_SCRIPT" --r2-only --dmg "$MH_OUT/Moda-Hub-v0.2.5-macos-arm64.dmg" --tag v0.2.5 --key "$PRIV_KEY_FILE" --sparkle-dir "$FAKE_SPARKLE"
)
[[ "$APPCAST_OUT" == "$MH_OUT/appcast.xml" && -f "$APPCAST_OUT" ]] || fail "missing R2 appcast.xml"
[[ "$(xmllint --nonet --xpath 'string(/rss/channel/item[1]/enclosure/@url)' "$APPCAST_OUT")" == "https://dl.modainnovation.com/modahub/v0.2.5/Moda-Hub-v0.2.5-macos-arm64.dmg" ]] || fail "enclosure URL mismatch"
grep -q '<!-- sparkle-signatures:' "$APPCAST_OUT" || fail "missing feed EdDSA signature"
grep -qi 'github\.com' "$APPCAST_OUT" && fail "leaked github.com URL"
for bad_ac_feed in "https://github.com/ModaInnovation/modahub/releases/latest/download/appcast.xml" "https://foo.github.io/modahub/appcast.xml"; do
    write_modahub_plist "$MH_REPO/App/Info-gh.plist" "$bad_ac_feed" "$PUB_KEY_B64" "11" "0.2.5"
    (cd "$MH_REPO" && PATH="$SHIMS:$PATH" SIGN_JSONL="$SIGN_JSONL" MOCK_MOUNT_PLIST="$MH_REPO/App/Info-gh.plist" MODA_INFO_PLIST="App/Info-gh.plist" MODA_OUTPUT_DIR="$MH_OUT" \
        bash "$APPCAST_SCRIPT" --r2-only --dmg "$MH_OUT/Moda-Hub-v0.2.5-macos-arm64.dmg" --tag v0.2.5 --key "$PRIV_KEY_FILE" --sparkle-dir "$FAKE_SPARKLE") >/dev/null 2>&1 && fail "accepted $bad_ac_feed"
done
(cd "$MH_REPO" && PATH="$SHIMS:$PATH" SIGN_JSONL="$SIGN_JSONL" MOCK_MOUNT_PLIST="$MH_REPO/App/Info.plist" MODA_INFO_PLIST="App/Info.plist" MODA_OUTPUT_DIR="$MH_OUT" \
    bash "$APPCAST_SCRIPT" --r2-only --dmg "$MH_OUT/Moda-Hub-v0.2.5-macos-arm64.dmg" --tag v0.2.5 --key "$ALT_PRIV_KEY_FILE" --sparkle-dir "$FAKE_SPARKLE") >/dev/null 2>&1 && fail "accepted mismatched key"
pass "appcast.sh --r2-only generates signed R2-only appcast and blocks GitHub family URLs"

# --- Test 5: upload-r2-release.sh --r2-only (H1, H3, H4, M2, proxy mode, --skip-appcast, non-dry-run --skip-latest) ---
ACCOUNT_ID="0123456789abcdef0123456789abcdef"
MOCK_API="http://127.0.0.1:${MOCK_PORT}/client/v4"
MOCK_PROXY="http://127.0.0.1:${MOCK_PORT}/internal/r2"
MOCK_PUB="http://127.0.0.1:${MOCK_PORT}/pub"
DMG_FILE="$MH_OUT/Moda-Hub-v0.2.5-macos-arm64.dmg"

# H1a: --r2-only + --skip-appcast still blocks GitHub --public-base-url
bash "$UPLOAD_SCRIPT" --r2-only --skip-appcast --public-base-url "https://modainnovation.github.io/dl" --slug modahub --tag v0.2.5 --dmg "$DMG_FILE" --dry-run >/dev/null 2>&1 && fail "accepted github.io --public-base-url"

# H1b + H4: strict feed signature & full XML URL scan (deltas, link, releaseNotesLink)
UNSIGNED_R2="$TMP_DIR/unsigned-r2.xml"
sed '/<!-- sparkle-signatures:/,$d' "$APPCAST_OUT" > "$UNSIGNED_R2"
printf '<!-- sparkle-signatures:\nedSignature: short==\nlength: 10\n-->\n' | cat "$UNSIGNED_R2" - > "$TMP_DIR/bad-sig-short.xml"
cp "$APPCAST_OUT" "$TMP_DIR/bad-sig-trailing.xml"; printf 'extra\n' >> "$TMP_DIR/bad-sig-trailing.xml"
sed 's|<title>Moda Hub</title>|<title>Moda Hub</title><sparkle:feedSignature>FAKE==</sparkle:feedSignature>|' "$UNSIGNED_R2" > "$TMP_DIR/bad-sig-elem.xml"
sed 's|</item>|<link>https://github.com/ModaInnovation/modahub</link></item>|' "$UNSIGNED_R2" > "$TMP_DIR/gh-link-u.xml"; sign_feed_xml "$PRIV_KEY_FILE" "$TMP_DIR/gh-link-u.xml" "$TMP_DIR/gh-link.xml"
sed 's|</item>|<sparkle:releaseNotesLink>https://foo.github.io/notes.html</sparkle:releaseNotesLink></item>|' "$UNSIGNED_R2" > "$TMP_DIR/gh-rn-u.xml"; sign_feed_xml "$PRIV_KEY_FILE" "$TMP_DIR/gh-rn-u.xml" "$TMP_DIR/gh-rn.xml"
sed 's|</item>|<sparkle:deltas><enclosure url="https://github.com/ModaInnovation/modahub/releases/download/v0.2.5/delta.delta" length="1" type="application/octet-stream"/></sparkle:deltas></item>|' "$UNSIGNED_R2" > "$TMP_DIR/gh-delta-u.xml"; sign_feed_xml "$PRIV_KEY_FILE" "$TMP_DIR/gh-delta-u.xml" "$TMP_DIR/gh-delta.xml"

for bad_ac in "$UNSIGNED_R2" "$TMP_DIR/bad-sig-short.xml" "$TMP_DIR/bad-sig-trailing.xml" "$TMP_DIR/bad-sig-elem.xml" "$TMP_DIR/gh-link.xml" "$TMP_DIR/gh-rn.xml" "$TMP_DIR/gh-delta.xml"; do
    bash "$UPLOAD_SCRIPT" --r2-only --slug modahub --tag v0.2.5 --dmg "$DMG_FILE" --appcast "$bad_ac" --dry-run >/dev/null 2>&1 && fail "accepted bad appcast $bad_ac"
done

# M2: prerelease guard & pre-upload .sha256 format validation
bash "$UPLOAD_SCRIPT" --r2-only --slug modahub --tag v0.2.5-rc.1 --dmg "$DMG_FILE" --appcast "$APPCAST_OUT" --dry-run >/dev/null 2>&1 && fail "prerelease allowed without --skip-latest --skip-appcast"
bash "$UPLOAD_SCRIPT" --r2-only --skip-latest --slug modahub --tag v0.2.5-rc.1 --dmg "$DMG_FILE" --appcast "$APPCAST_OUT" --dry-run >/dev/null 2>&1 && fail "prerelease allowed without --skip-appcast"
bash "$UPLOAD_SCRIPT" --r2-only --skip-latest --skip-appcast --slug modahub --tag v0.2.5-rc.1 --dmg "$DMG_FILE" --dry-run >/dev/null
DMG_SHA_LC=$(shasum -a 256 "$DMG_FILE" | awk '{print tolower($1)}')
DMG_SHA_UC=$(printf '%s' "$DMG_SHA_LC" | tr '[:lower:]' '[:upper:]')
printf '%s  Moda-Hub-v0.2.5-macos-arm64.dmg\n' "$DMG_SHA_UC" > "$TMP_DIR/bad-uc.sha256"
printf '%s Moda-Hub-v0.2.5-macos-arm64.dmg\n' "$DMG_SHA_LC" > "$TMP_DIR/bad-sp.sha256"
printf '%s  wrong.dmg\n' "$DMG_SHA_LC" > "$TMP_DIR/bad-fn.sha256"
for bad_sha in "$TMP_DIR/bad-uc.sha256" "$TMP_DIR/bad-sp.sha256" "$TMP_DIR/bad-fn.sha256"; do
    bash "$UPLOAD_SCRIPT" --r2-only --slug modahub --tag v0.2.5 --dmg "$DMG_FILE" --sha256-file "$bad_sha" --appcast "$APPCAST_OUT" --dry-run >/dev/null 2>&1 && fail "accepted malformed .sha256: $bad_sha"
done

# Full atomic upload + public verification + --no-overwrite-immutable + H3 stale cache retry
python3 -c 'import json,sys; st=json.load(open(sys.argv[1])); st["pub_seq"]={"modahub/appcast.xml":[{"status":200,"body":"<rss><channel><item><enclosure url=\"stale\"/></item></channel></rss>"}]}; json.dump(st,open(sys.argv[1],"w"))' "$MOCK_STATE"
: > "$MOCK_LOG"
MODA_R2_TEST_ALLOW_LOOPBACK_API=1 MODA_R2_TEST_PUBLIC_BASE_URL="$MOCK_PUB" R2_VERIFY_ATTEMPTS=3 R2_VERIFY_DELAY_SECONDS=0 \
CLOUDFLARE_ACCOUNT_ID="$ACCOUNT_ID" CLOUDFLARE_R2_API_TOKEN="tok_direct" \
bash "$UPLOAD_SCRIPT" --r2-only --no-overwrite-immutable --api-base-url "$MOCK_API" --slug modahub --tag v0.2.5 \
    --dmg "$DMG_FILE" --appcast "$APPCAST_OUT" >/dev/null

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
    ("GET", "/pub/modahub/appcast.xml"), # attempt 1: stale cache -> retry
    ("GET", "/pub/modahub/appcast.xml"), # attempt 2: exact SHA-256 match
    ("PUT", f"{base}/modahub/latest.json"),
    ("GET", "/pub/modahub/latest.json"),
]
assert reqs == expected, f"unexpected sequence: {reqs}"
PY

MODA_R2_TEST_ALLOW_LOOPBACK_API=1 MODA_R2_TEST_PUBLIC_BASE_URL="$MOCK_PUB" CLOUDFLARE_ACCOUNT_ID="$ACCOUNT_ID" CLOUDFLARE_R2_API_TOKEN="tok_direct" \
bash "$UPLOAD_SCRIPT" --r2-only --no-overwrite-immutable --api-base-url "$MOCK_API" --slug modahub --tag v0.2.5 \
    --dmg "$DMG_FILE" --appcast "$APPCAST_OUT" >/dev/null 2>&1 && fail "allowed overwriting immutable DMG"

# Public DMG 500 aborts before BOTH appcast.xml and latest.json; public appcast 500/mismatch aborts before latest.json
python3 -c 'import json,sys; st=json.load(open(sys.argv[1])); st["pub_overrides"]={"modahub/v0.2.5/Moda-Hub-v0.2.5-macos-arm64.dmg":{"status":500,"body":"err"}}; json.dump(st,open(sys.argv[1],"w"))' "$MOCK_STATE"
: > "$MOCK_LOG"
MODA_R2_TEST_ALLOW_LOOPBACK_API=1 MODA_R2_TEST_PUBLIC_BASE_URL="$MOCK_PUB" R2_VERIFY_ATTEMPTS=2 R2_VERIFY_DELAY_SECONDS=0 \
CLOUDFLARE_ACCOUNT_ID="$ACCOUNT_ID" CLOUDFLARE_R2_API_TOKEN="tok_direct" \
bash "$UPLOAD_SCRIPT" --r2-only --api-base-url "$MOCK_API" --slug modahub --tag v0.2.5 --dmg "$DMG_FILE" --appcast "$APPCAST_OUT" >/dev/null 2>&1 && fail "should fail on DMG 500"
grep -q 'appcast\.xml' "$MOCK_LOG" && fail "touched appcast.xml after DMG verify failed"
grep -q 'latest\.json' "$MOCK_LOG" && fail "touched latest.json after DMG verify failed"

python3 -c 'import json,sys; st=json.load(open(sys.argv[1])); st["pub_overrides"]={"modahub/appcast.xml":{"status":200,"body":"<rss><channel><item><enclosure url=\"wrong\"/></item></channel></rss>"}}; json.dump(st,open(sys.argv[1],"w"))' "$MOCK_STATE"
: > "$MOCK_LOG"
MODA_R2_TEST_ALLOW_LOOPBACK_API=1 MODA_R2_TEST_PUBLIC_BASE_URL="$MOCK_PUB" R2_VERIFY_ATTEMPTS=2 R2_VERIFY_DELAY_SECONDS=0 \
CLOUDFLARE_ACCOUNT_ID="$ACCOUNT_ID" CLOUDFLARE_R2_API_TOKEN="tok_direct" \
bash "$UPLOAD_SCRIPT" --r2-only --api-base-url "$MOCK_API" --slug modahub --tag v0.2.5 --dmg "$DMG_FILE" --appcast "$APPCAST_OUT" >/dev/null 2>&1 && fail "should fail on appcast SHA mismatch"
grep -q 'latest\.json' "$MOCK_LOG" && fail "touched latest.json after appcast verify failed"

# --r2-only + proxy mode + --skip-appcast + non-dry-run --skip-latest + clean staging-dir
python3 -c 'import json,sys; st=json.load(open(sys.argv[1])); st["pub_overrides"]={}; json.dump(st,open(sys.argv[1],"w"))' "$MOCK_STATE"
STAGING_SKIP="$TMP_DIR/staging-skip"
: > "$MOCK_LOG"
MODA_R2_TEST_ALLOW_LOOPBACK_API=1 MODA_R2_TEST_PUBLIC_BASE_URL="$MOCK_PUB" R2_VERIFY_ATTEMPTS=2 R2_VERIFY_DELAY_SECONDS=0 \
MODA_R2_UPLOAD_PROXY_URL="$MOCK_PROXY" MODA_R2_UPLOAD_TOKEN="proxy_tok_r2only" \
bash "$UPLOAD_SCRIPT" --r2-only --skip-appcast --skip-latest --staging-dir "$STAGING_SKIP" \
    --slug modahub --tag v0.2.5-rc.1 --dmg "$DMG_FILE" >/dev/null
[[ ! -e "$STAGING_SKIP/latest.json" ]] || fail "--skip-latest created latest.json in staging-dir"
grep -qE 'appcast\.xml|latest\.json' "$MOCK_LOG" && fail "--skip-appcast/--skip-latest touched pointer objects"
pass "upload-r2-release.sh --r2-only enforces strict feed sig, full XML URL scan, SHA-256 cache retry, prerelease guard, proxy + skip flags"

# --- Test 6: prepare-signing.sh (.p12 + M3 cleanup on failure), runner-signing.sh cert.pem branch, & real codesign + --expected-cert-sha256 ---
P12_DIR="$TMP_DIR/p12-test"
mkdir -p "$P12_DIR"
make_cert_p12() {
    local prefix=$1 cn=$2
    /usr/bin/openssl req -new -x509 -newkey rsa:2048 -nodes -sha256 -days 1 -subj "/CN=${cn}" \
        -addext 'basicConstraints=critical,CA:FALSE' -addext 'keyUsage=critical,digitalSignature' \
        -addext 'extendedKeyUsage=critical,codeSigning' -keyout "${prefix}.key" -out "${prefix}.crt" 2>/dev/null
    /usr/bin/openssl pkcs12 -export -name "$cn" -in "${prefix}.crt" -inkey "${prefix}.key" -out "${prefix}.p12" -passout pass:testpass 2>/dev/null
}
make_cert_p12 "$P12_DIR/app" "Moda Hub Test Signing"
make_cert_p12 "$P12_DIR/fw" "Sparkle Mock Signing"

P12_B64=$(base64 < "$P12_DIR/app.p12" | tr -d '\n')
P12_SHA256=$(openssl x509 -in "$P12_DIR/app.crt" -noout -fingerprint -sha256 | cut -d= -f2 | tr -d ':')
P12_SHA1=$(openssl x509 -in "$P12_DIR/app.crt" -noout -fingerprint -sha1 | cut -d= -f2 | tr -d ':')
FW_SHA256=$(openssl x509 -in "$P12_DIR/fw.crt" -noout -fingerprint -sha256 | cut -d= -f2 | tr -d ':')
FW_SHA1=$(openssl x509 -in "$P12_DIR/fw.crt" -noout -fingerprint -sha1 | cut -d= -f2 | tr -d ':')

# M3: failure cleans up temporary keychain and all secret files
(cd "$MH_REPO" && MODA_INFO_PLIST="App/Info.plist" MODA_SIGNING_DIR="$P12_DIR/bad" \
    APPLE_CERTIFICATE_P12_BASE64="$P12_B64" APPLE_CERTIFICATE_PASSWORD="testpass" \
    SPARKLE_PRIVATE_KEY="$PRIV_KEY_B64" MODA_SIGNING_CERT_SHA256="0000000000000000000000000000000000000000000000000000000000000000" \
    bash "$PREPARE_SCRIPT") >/dev/null 2>&1 && fail "prepare-signing.sh accepted mismatched SHA-256"
for leftover in "Moda Hub.keychain-db" unlock cert.pem identity.sha1 sparkle.ed25519 identity.p12; do
    [[ ! -e "$P12_DIR/bad/$leftover" ]] || fail "prepare-signing.sh left behind $leftover after failure"
done

(cd "$MH_REPO" && MODA_INFO_PLIST="App/Info.plist" MODA_SIGNING_DIR="$P12_DIR/ok" \
    APPLE_CERTIFICATE_P12_BASE64="$P12_B64" APPLE_CERTIFICATE_PASSWORD="testpass" \
    SPARKLE_PRIVATE_KEY="$PRIV_KEY_B64" MODA_SIGNING_CERT_SHA256="$P12_SHA256" \
    bash "$PREPARE_SCRIPT") >/dev/null
APP_KC="$P12_DIR/ok/Moda Hub.keychain-db"
TEMP_KEYCHAINS+=("$APP_KC")
[[ "$(cat "$P12_DIR/ok/identity.sha1")" == "$P12_SHA1" && -s "$P12_DIR/ok/cert.pem" && -s "$P12_DIR/ok/sparkle.ed25519" && ! -e "$P12_DIR/ok/identity.p12" ]] \
    || fail "prepare-signing.sh .p12 output mismatch"

# runner-signing.sh cert.pem branch + case-insensitive identity match (L2)
RUNNER_SHIMS="$TMP_DIR/runner-shims"
RUNNER_LOG="$TMP_DIR/runner.log"
mkdir -p "$RUNNER_SHIMS" "$TMP_DIR/runner-tmp"
cat > "$RUNNER_SHIMS/security" <<'SHIM'
#!/bin/bash
printf 'security %s\n' "$*" >> "$RUNNER_LOG"
if [[ "${1:-}" == "find-identity" ]]; then printf '  1) %s "Moda Hub Test Signing"\n' "$MOCK_UPPER_SHA1"; fi
SHIM
cat > "$RUNNER_SHIMS/sudo" <<'SHIM'
#!/bin/bash
printf 'sudo %s\n' "$*" >> "$RUNNER_LOG"
[[ -s "${@: -1}" ]]
SHIM
chmod +x "$RUNNER_SHIMS/security" "$RUNNER_SHIMS/sudo"
cp -R "$P12_DIR/ok" "$P12_DIR/runner-ok"
printf '%s\n' "$(printf '%s' "$P12_SHA1" | tr '[:upper:]' '[:lower:]')" > "$P12_DIR/runner-ok/identity.sha1"
(cd "$MH_REPO" && PATH="$RUNNER_SHIMS:$PATH" RUNNER_LOG="$RUNNER_LOG" MOCK_UPPER_SHA1="$P12_SHA1" \
    RUNNER_ENVIRONMENT=github-hosted RUNNER_OS=macOS RUNNER_TEMP="$TMP_DIR/runner-tmp" \
    MODA_INFO_PLIST="App/Info.plist" MODA_SIGNING_DIR="$P12_DIR/runner-ok" \
    bash "$RUNNER_SCRIPT") >/dev/null
grep -q 'find-certificate' "$RUNNER_LOG" && fail "runner-signing.sh called find-certificate despite cert.pem"
grep -q 'add-trusted-cert' "$RUNNER_LOG" || fail "runner-signing.sh did not trust cert.pem"

# 自托管跑机：物理机拒绝，虚拟机放行
cat > "$RUNNER_SHIMS/sysctl" <<'SHIM'
#!/bin/bash
printf '%s\n' "$MOCK_VMM"
SHIM
chmod +x "$RUNNER_SHIMS/sysctl"
run_self_hosted() {
    : > "$RUNNER_LOG"
    (cd "$MH_REPO" && PATH="$RUNNER_SHIMS:$PATH" RUNNER_LOG="$RUNNER_LOG" MOCK_UPPER_SHA1="$P12_SHA1" MOCK_VMM="$1" \
        RUNNER_ENVIRONMENT=self-hosted RUNNER_OS=macOS RUNNER_TEMP="$TMP_DIR/runner-tmp" \
        MODA_INFO_PLIST="App/Info.plist" MODA_SIGNING_DIR="$P12_DIR/runner-ok" \
        bash "$RUNNER_SCRIPT") >/dev/null 2>&1
}
run_self_hosted 0 && fail "runner-signing.sh ran on a physical self-hosted machine"
[[ ! -s "$RUNNER_LOG" ]] || fail "runner-signing.sh touched the keychain on a physical machine"
run_self_hosted 1 || fail "runner-signing.sh rejected a self-hosted VM"
grep -q 'add-trusted-cert' "$RUNNER_LOG" || fail "runner-signing.sh did not trust the certificate in a VM"

# Real codesign + --expected-cert-sha256 positive & negative + Sparkle.framework signature preserved
while IFS= read -r kc_line; do
    [[ -n "$kc_line" ]] && ORIG_KEYCHAINS+=("$kc_line")
done < <(security list-keychains -d user | sed -E 's/^[[:space:]]*"//; s/"[[:space:]]*$//')

FW_KC="$P12_DIR/fw.keychain-db"
TEMP_KEYCHAINS+=("$FW_KC")
security create-keychain -p "fwpass" "$FW_KC"
security unlock-keychain -p "fwpass" "$FW_KC"
security import "$P12_DIR/fw.p12" -P "testpass" -T /usr/bin/codesign -T /usr/bin/security -f pkcs12 -k "$FW_KC" >/dev/null
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "fwpass" "$FW_KC" >/dev/null
KEYCHAINS_MODIFIED=true
security list-keychains -d user -s "$APP_KC" "$FW_KC" ${ORIG_KEYCHAINS[@]+"${ORIG_KEYCHAINS[@]}"}

REAL_SPARKLE="$TMP_DIR/real-sparkle"
mkdir -p "$REAL_SPARKLE/Sparkle.framework/Versions/A/Resources"
cc -arch arm64 -dynamiclib -install_name "@rpath/Sparkle.framework/Versions/A/Sparkle" "$TMP_DIR/mh.c" -o "$REAL_SPARKLE/Sparkle.framework/Versions/A/Sparkle"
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

REAL_OUT="$TMP_DIR/real-signed-out"
security unlock-keychain -p "$(cat "$P12_DIR/ok/unlock")" "$APP_KC"
(cd "$MH_REPO" && MODA_INFO_PLIST="App/Info.plist" MODA_OUTPUT_DIR="$REAL_OUT" \
    bash "$SIGN_SCRIPT" --unsigned-app "$TMP_DIR/mh-unsigned/Moda Hub.app" --sparkle-dir "$REAL_SPARKLE" \
    --refresh-info-plist --keychain "$APP_KC" --pin-leaf-sha1 "$P12_SHA1" \
    --expected-cert-sha256 "$P12_SHA256" --dmg-name "Moda-Hub-v0.2.5-macos-arm64.dmg" --write-sha256) >/dev/null

# Verify Sparkle.framework inside signed app STILL has FW_SHA256 (not re-signed with APP cert)
mkdir -p "$TMP_DIR/fw-cert-check"
codesign -d --extract-certificates="$TMP_DIR/fw-cert-check/c-" "$REAL_OUT/Moda Hub.app/Contents/Frameworks/Sparkle.framework" >/dev/null 2>&1
ACTUAL_FW_SHA256=$(openssl x509 -inform DER -in "$TMP_DIR/fw-cert-check/c-0" -noout -fingerprint -sha256 | cut -d= -f2 | tr -d ':')
[[ "$ACTUAL_FW_SHA256" == "$FW_SHA256" ]] || fail "Sparkle.framework was re-signed (got $ACTUAL_FW_SHA256, expected $FW_SHA256)"

# Negative: wrong --expected-cert-sha256 must fail
(cd "$MH_REPO" && MODA_INFO_PLIST="App/Info.plist" MODA_OUTPUT_DIR="$TMP_DIR/real-bad-out" \
    bash "$SIGN_SCRIPT" --unsigned-app "$TMP_DIR/mh-unsigned/Moda Hub.app" --sparkle-dir "$REAL_SPARKLE" \
    --refresh-info-plist --keychain "$APP_KC" --pin-leaf-sha1 "$P12_SHA1" \
    --expected-cert-sha256 "$FW_SHA256") >/dev/null 2>&1 && fail "real codesign accepted mismatched --expected-cert-sha256"
pass "prepare-signing (.p12 + M3 cleanup), runner-signing (cert.pem + grep -Fi), and real codesign (+ --expected-cert-sha256 & Sparkle preserved) pass"

echo "ALL SELF-UPDATE SHARED TESTS PASSED"
