#!/bin/bash
set -euo pipefail

# Prevent CI runner environment (e.g., GITHUB_REPOSITORY=ModaInnovation/.github) from leaking into fixtures.
unset GITHUB_REPOSITORY GH_REPO GITHUB_REF_NAME R2_APP_SLUG MODA_R2_APP_SLUG
unset MODA_RELEASE_TAG MODA_PREVIOUS_RELEASE_TAG
unset MODA_RELEASE_NOTES MODA_RELEASE_NOTES_FILE MODA_RELEASE_NOTES_HTML_FILE MODA_RELEASE_NOTES_SUMMARY_FILE

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
RELEASE_NOTES_SCRIPT="$ROOT_DIR/scripts/macos/release-notes.sh"
PUBLISH_SCRIPT="$ROOT_DIR/scripts/macos/publish.sh"
UPLOAD_SCRIPT="$ROOT_DIR/scripts/macos/upload-r2-release.sh"
APPCAST_SCRIPT="$ROOT_DIR/scripts/macos/appcast.sh"
VERIFY_SCRIPT="$ROOT_DIR/scripts/macos/verify-distribution.sh"

TMP_DIR=$(mktemp -d)
cleanup() {
    rm -rf -- "$TMP_DIR"
}
trap cleanup EXIT

pass() { printf 'PASS: %s\n' "$1"; }
fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }

file_size_bytes() {
    stat -c %s "$1" 2>/dev/null || stat -f %z "$1"
}

compute_sha256() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print tolower($1)}'
    else
        shasum -a 256 "$1" | awk '{print tolower($1)}'
    fi
}

assert_no_control_chars_and_valid_utf8() {
    local path=$1 max_bytes=$2 max_chars=${3:-0}
    python3 - "$path" "$max_bytes" "$max_chars" <<'PY'
import sys

path = sys.argv[1]
max_bytes = int(sys.argv[2])
max_chars = int(sys.argv[3])
raw = open(path, "rb").read()
assert len(raw) <= max_bytes, f"{path}: {len(raw)} bytes exceeds limit {max_bytes}"
text = raw.decode("utf-8")
if max_chars > 0:
    stripped = text.rstrip("\n")
    assert len(stripped) <= max_chars, f"{path}: {len(stripped)} chars exceeds limit {max_chars}"
for idx, ch in enumerate(text):
    code = ord(ch)
    if code < 0x20 and ch not in ("\t", "\n"):
        raise AssertionError(f"{path}: forbidden control byte 0x{code:02x} at index {idx}")
    if code == 0x7F:
        raise AssertionError(f"{path}: forbidden DEL byte at index {idx}")
PY
}

FOOTER_EN="For Macs with Apple silicon running macOS 15 or later."
FOOTER_ZH="适用于 Apple 芯片 Mac，需 macOS 15 或更新版本。"

# --- Helper: init isolated git repo ---
init_git_repo() {
    local dir=$1
    mkdir -p "$dir"
    git -C "$dir" init -q -b main
    git -C "$dir" config user.name "Moda CI"
    git -C "$dir" config user.email "ci@modainnovation.com"
    git -C "$dir" config commit.gpgsign false
    git -C "$dir" config tag.gpgsign false
}

commit_msg() {
    local dir=$1 msg=$2
    printf '%s\n' "$msg" >> "$dir/history.txt"
    git -C "$dir" add history.txt
    git -C "$dir" commit -q -m "$msg"
}

# --- Test 1: Strict priority order & footer deduplication ---
PRIO_REPO="$TMP_DIR/prio-repo"
init_git_repo "$PRIO_REPO"
commit_msg "$PRIO_REPO" "feat: initial commit"
git -C "$PRIO_REPO" tag -a v0.1.0 -m "Initial annotated release"
commit_msg "$PRIO_REPO" "fix: resolve menu layout issue"
git -C "$PRIO_REPO" tag -a v0.2.0 -m "Annotated tag notes for v0.2.0"

GH_STUB_DIR="$TMP_DIR/gh-stubs"
mkdir -p "$GH_STUB_DIR"
GH_LOG="$TMP_DIR/gh-calls.log"
cat > "$GH_STUB_DIR/gh" <<'SHIM'
#!/bin/bash
printf '%s\n' "$*" >> "$MOCK_GH_LOG"
if [[ "${MOCK_GH_MODE:-ok}" == "fail" ]]; then
    echo "network down" >&2
    exit 1
fi
if [[ "${MOCK_GH_MODE:-ok}" == "changelog_only" ]]; then
    printf '**Full Changelog**: https://github.com/ModaInnovation/demo/compare/v0.1.0...v0.2.0\n'
    exit 0
fi
printf '## What'\''s Changed\n\n* feat: API generated note by @yakwu\n\n**Full Changelog**: https://github.com/ModaInnovation/demo/compare/v0.1.0...v0.2.0\n'
SHIM
chmod +x "$GH_STUB_DIR/gh"

EXPLICIT_FILE="$TMP_DIR/explicit.md"
cat > "$EXPLICIT_FILE" <<EOF
## Highlights

- Explicit file override wins
EOF

# 1a: --notes-file beats MODA_RELEASE_NOTES, annotated tag, gh API, git log
OUT_1A="$TMP_DIR/out-1a"
(
    cd "$PRIO_REPO"
    PATH="$GH_STUB_DIR:$PATH" MOCK_GH_LOG="$GH_LOG" \
    MODA_RELEASE_NOTES="Env override should lose" \
    bash "$RELEASE_NOTES_SCRIPT" --tag v0.2.0 --repo ModaInnovation/demo \
        --notes-file "$EXPLICIT_FILE" \
        --output-md "$OUT_1A/notes.md" \
        --output-html "$OUT_1A/notes.html" \
        --output-summary "$OUT_1A/notes.txt"
)
grep -q "Explicit file override wins" "$OUT_1A/notes.md" || fail "1a: missing explicit file content"
grep -q "Env override should lose" "$OUT_1A/notes.md" && fail "1a: env overrode --notes-file"
grep -q "Annotated tag notes" "$OUT_1A/notes.md" && fail "1a: annotated tag overrode --notes-file"
[[ "$(grep -Fc "$FOOTER_EN" "$OUT_1A/notes.md")" -eq 1 ]] || fail "1a: EN footer count != 1"
[[ "$(grep -Fc "$FOOTER_ZH" "$OUT_1A/notes.md")" -eq 1 ]] || fail "1a: ZH footer count != 1"

# 1b: MODA_RELEASE_NOTES with existing footer is not duplicated and beats annotated tag
OUT_1B="$TMP_DIR/out-1b"
ENV_WITH_FOOTER=$(printf 'Env override body\n\n%s\n\n%s' "$FOOTER_EN" "$FOOTER_ZH")
(
    cd "$PRIO_REPO"
    PATH="$GH_STUB_DIR:$PATH" MOCK_GH_LOG="$GH_LOG" \
    MODA_RELEASE_NOTES="$ENV_WITH_FOOTER" \
    bash "$RELEASE_NOTES_SCRIPT" --tag v0.2.0 --repo ModaInnovation/demo \
        --output-md "$OUT_1B/notes.md"
)
grep -q "Env override body" "$OUT_1B/notes.md" || fail "1b: missing env override"
[[ "$(grep -Fc "$FOOTER_EN" "$OUT_1B/notes.md")" -eq 1 ]] || fail "1b: EN footer duplicated"
[[ "$(grep -Fc "$FOOTER_ZH" "$OUT_1B/notes.md")" -eq 1 ]] || fail "1b: ZH footer duplicated"

# 1c: Annotated tag beats gh API and git log; PGP signature block is stripped
: > "$GH_LOG"
OUT_1C="$TMP_DIR/out-1c"
(
    cd "$PRIO_REPO"
    PATH="$GH_STUB_DIR:$PATH" MOCK_GH_LOG="$GH_LOG" \
    bash "$RELEASE_NOTES_SCRIPT" --tag v0.2.0 --repo ModaInnovation/demo \
        --output-md "$OUT_1C/notes.md"
)
grep -q "Annotated tag notes for v0.2.0" "$OUT_1C/notes.md" || fail "1c: annotated tag body missing"
[[ ! -s "$GH_LOG" ]] || fail "1c: gh API should not be called when annotated tag exists"

# Simulated signed annotated tag object body stripping
TAG_SIG_REPO="$TMP_DIR/tag-sig-repo"
init_git_repo "$TAG_SIG_REPO"
commit_msg "$TAG_SIG_REPO" "feat: signed tag test"
TAG_OBJ_TEXT=$(printf 'object %s\ntype commit\ntag v0.5.0\ntagger Moda CI <ci@modainnovation.com> 1700000000 +0000\n\nRelease body before sig\n-----BEGIN PGP SIGNATURE-----\nFAKE_SIGNATURE_BLOCK\n-----END PGP SIGNATURE-----\n' "$(git -C "$TAG_SIG_REPO" rev-parse HEAD)")
TAG_SHA=$(printf '%s' "$TAG_OBJ_TEXT" | git -C "$TAG_SIG_REPO" hash-object -t tag -w --stdin)
git -C "$TAG_SIG_REPO" update-ref refs/tags/v0.5.0 "$TAG_SHA"
OUT_SIG=$(cd "$TAG_SIG_REPO" && bash "$RELEASE_NOTES_SCRIPT" --tag v0.5.0)
grep -q "Release body before sig" <<< "$OUT_SIG" || fail "1c: signed tag body missing"
grep -q "BEGIN PGP SIGNATURE" <<< "$OUT_SIG" && fail "1c: PGP signature block leaked"

# 1d: Footer-only when outside git repo with no notes
OUT_EMPTY_DIR="$TMP_DIR/no-git"
mkdir -p "$OUT_EMPTY_DIR"
OUT_1D=$(cd "$OUT_EMPTY_DIR" && GITHUB_REPOSITORY="" GH_REPO="" bash "$RELEASE_NOTES_SCRIPT" --tag v0.1.0)
EXPECTED_FOOTER=$(printf '%s\n\n%s' "$FOOTER_EN" "$FOOTER_ZH")
[[ "$OUT_1D" == "$EXPECTED_FOOTER" ]] || fail "1d: expected footer-only output, got: $OUT_1D"

# 1e: Footer-only when 0 commits between previous tag and HEAD and gh fails
EMPTY_RANGE_REPO="$TMP_DIR/empty-range"
init_git_repo "$EMPTY_RANGE_REPO"
commit_msg "$EMPTY_RANGE_REPO" "feat: base"
git -C "$EMPTY_RANGE_REPO" tag v0.1.0
git -C "$EMPTY_RANGE_REPO" tag v0.1.1
OUT_1E=$(cd "$EMPTY_RANGE_REPO" && PATH="$GH_STUB_DIR:$PATH" MOCK_GH_LOG="$GH_LOG" MOCK_GH_MODE=fail \
    bash "$RELEASE_NOTES_SCRIPT" --tag v0.1.1 --previous-tag v0.1.0 --repo ModaInnovation/demo)
[[ "$OUT_1E" == "$EXPECTED_FOOTER" ]] || fail "1e: expected footer-only for empty range, got: $OUT_1E"
pass "strict priority order, signed annotated tag stripping, and footer deduplication"

# --- Test 2: Lightweight tag MUST NOT be treated as annotated tag body ---
LW_REPO="$TMP_DIR/lightweight-repo"
init_git_repo "$LW_REPO"
commit_msg "$LW_REPO" "feat: base commit"
git -C "$LW_REPO" tag v0.1.0
printf 'change\n' >> "$LW_REPO/history.txt"
git -C "$LW_REPO" add history.txt
git -C "$LW_REPO" commit -q -m "feat: headline" -m "SECRET_LIGHTWEIGHT_COMMIT_BODY"
git -C "$LW_REPO" tag v0.2.0

# 2a: Lightweight tag falls through to gh API stub with previous_tag_name=v0.1.0
: > "$GH_LOG"
OUT_2A="$TMP_DIR/out-2a"
(
    cd "$LW_REPO"
    PATH="$GH_STUB_DIR:$PATH" MOCK_GH_LOG="$GH_LOG" MOCK_GH_MODE=ok \
    bash "$RELEASE_NOTES_SCRIPT" --tag v0.2.0 --repo ModaInnovation/demo \
        --output-md "$OUT_2A/notes.md"
)
grep -q "API generated note by @yakwu" "$OUT_2A/notes.md" || fail "2a: lightweight tag did not fall through to gh API"
grep -q "SECRET_LIGHTWEIGHT_COMMIT_BODY" "$OUT_2A/notes.md" && fail "2a: lightweight tag commit body leaked!"
grep -q "repos/ModaInnovation/demo/releases/generate-notes" "$GH_LOG" || fail "2a: missing generate-notes call"
grep -q "tag_name=v0.2.0" "$GH_LOG" || fail "2a: missing tag_name param"
grep -q "previous_tag_name=v0.1.0" "$GH_LOG" || fail "2a: missing previous_tag_name param"

# 2b: When gh API fails, lightweight tag falls back to git log subject under ## What's New (still no commit body)
OUT_2B="$TMP_DIR/out-2b"
(
    cd "$LW_REPO"
    PATH="$GH_STUB_DIR:$PATH" MOCK_GH_LOG="$GH_LOG" MOCK_GH_MODE=fail \
    bash "$RELEASE_NOTES_SCRIPT" --tag v0.2.0 --repo ModaInnovation/demo \
        --output-md "$OUT_2B/notes.md"
)
grep -q "## What's New" "$OUT_2B/notes.md" || fail "2b: missing ## What's New header"
grep -q "^- feat: headline$" "$OUT_2B/notes.md" || fail "2b: missing git log subject bullet"
grep -q "SECRET_LIGHTWEIGHT_COMMIT_BODY" "$OUT_2B/notes.md" && fail "2b: lightweight tag commit body leaked in git log fallback!"

# 2c: When gh API returns only Full Changelog link, fall over to git log
OUT_2C="$TMP_DIR/out-2c"
(
    cd "$LW_REPO"
    PATH="$GH_STUB_DIR:$PATH" MOCK_GH_LOG="$GH_LOG" MOCK_GH_MODE=changelog_only \
    bash "$RELEASE_NOTES_SCRIPT" --tag v0.2.0 --repo ModaInnovation/demo \
        --output-md "$OUT_2C/notes.md"
)
grep -q "## What's New" "$OUT_2C/notes.md" || fail "2c: changelog-only response did not fall over to git log"
grep -q "^- feat: headline$" "$OUT_2C/notes.md" || fail "2c: missing git log bullet after changelog-only failover"
pass "lightweight tag ignored, annotated tag honored, and generate-notes failovers work"

# --- Test 3: git log fallback caps (25 after prev tag excl merges, 20 on first tag) ---
LOG_REPO="$TMP_DIR/log-repo"
init_git_repo "$LOG_REPO"
commit_msg "$LOG_REPO" "feat: initial"
git -C "$LOG_REPO" tag v0.1.0
for i in $(seq 1 30); do
    commit_msg "$LOG_REPO" "fix: commit number $i"
done
git -C "$LOG_REPO" checkout -q -b side-branch HEAD~2
printf 'side\n' >> "$LOG_REPO/side.txt"
git -C "$LOG_REPO" add side.txt
git -C "$LOG_REPO" commit -q -m "feat: side branch commit"
git -C "$LOG_REPO" checkout -q main
git -C "$LOG_REPO" merge -q --no-ff side-branch -m "Merge branch 'side-branch'"
git -C "$LOG_REPO" tag v0.2.0

OUT_3A="$TMP_DIR/out-3a"
(
    cd "$LOG_REPO"
    PATH="$GH_STUB_DIR:$PATH" MOCK_GH_LOG="$GH_LOG" MOCK_GH_MODE=fail \
    bash "$RELEASE_NOTES_SCRIPT" --tag v0.2.0 --repo ModaInnovation/demo --output-md "$OUT_3A/notes.md"
)
COUNT_3A=$(grep -c '^- ' "$OUT_3A/notes.md")
[[ "$COUNT_3A" -eq 25 ]] || fail "3a: expected 25 bullets, got $COUNT_3A"
grep -q "Merge branch" "$OUT_3A/notes.md" && fail "3a: merge commit was not excluded"

FIRST_REPO="$TMP_DIR/first-repo"
init_git_repo "$FIRST_REPO"
for i in $(seq 1 25); do
    commit_msg "$FIRST_REPO" "feat: first tag item $i"
done
git -C "$FIRST_REPO" tag v0.1.0
OUT_3B="$TMP_DIR/out-3b"
(
    cd "$FIRST_REPO"
    PATH="$GH_STUB_DIR:$PATH" MOCK_GH_LOG="$GH_LOG" MOCK_GH_MODE=fail \
    bash "$RELEASE_NOTES_SCRIPT" --tag v0.1.0 --repo ModaInnovation/demo --output-md "$OUT_3B/notes.md"
)
COUNT_3B=$(grep -c '^- ' "$OUT_3B/notes.md")
[[ "$COUNT_3B" -eq 20 ]] || fail "3b: expected 20 bullets on first tag, got $COUNT_3B"
pass "git log fallback excludes merges and enforces 25 / 20 bullet caps"

# --- Test 4: Hostile special chars, shell metachars, control bytes, Unicode, >4096 UTF-8 truncation ---
PWN1="$TMP_DIR/pwned-cmd"
PWN2="$TMP_DIR/pwned-backtick"
HOSTILE_INPUT="$TMP_DIR/hostile.md"
python3 - "$HOSTILE_INPUT" "$PWN1" "$PWN2" <<'PY'
import sys

path, pwn1, pwn2 = sys.argv[1:4]
lines = [
    "## What's New 新功能 🚀",
    "",
    f"- Fix <script>alert(1)</script> <style>body{{display:none}}</style> <iframe src=x></iframe>",
    f"- Handle ]]> and <!DOCTYPE html> and <!ENTITY xxe 'boom'> cleanly",
    f'- Literal shell: $(touch "{pwn1}") and `touch "{pwn2}"` with "double" and \'single\' quotes',
    "- Control chars: \x00null \x07bell \x1b[31mred\x1b[0m \x7fdel 中文测试 🎉",
    "<!-- hidden internal comment should disappear -->",
    "",
    "- " + ("中文与English混合长日志条目🙂 " * 260),
]
with open(path, "wb") as fh:
    fh.write("\n".join(lines).encode("utf-8"))
PY

OUT_4="$TMP_DIR/out-4"
bash "$RELEASE_NOTES_SCRIPT" --tag v1.0.0 --notes-file "$HOSTILE_INPUT" \
    --output-md "$OUT_4/notes.md" \
    --output-html "$OUT_4/notes.html" \
    --output-summary "$OUT_4/notes.txt"

[[ ! -e "$PWN1" ]] || fail "4: command substitution executed!"
[[ ! -e "$PWN2" ]] || fail "4: backtick substitution executed!"
assert_no_control_chars_and_valid_utf8 "$OUT_4/notes.md" 65536
assert_no_control_chars_and_valid_utf8 "$OUT_4/notes.html" 4096
assert_no_control_chars_and_valid_utf8 "$OUT_4/notes.txt" 4000 4000

python3 - "$OUT_4/notes.html" "$OUT_4/notes.txt" "$OUT_4/notes.md" <<'PY'
import re, sys, xml.etree.ElementTree as ET

html_text = open(sys.argv[1], "r", encoding="utf-8").read()
summary_text = open(sys.argv[2], "r", encoding="utf-8").read()
md_text = open(sys.argv[3], "r", encoding="utf-8").read()

lower_html = html_text.lower()
for forbidden in ("<script", "<style", "<iframe", "]]>", "<!doctype", "<!entity", "hidden internal comment"):
    assert forbidden not in lower_html, f"forbidden token in HTML: {forbidden}"
assert "&lt;script&gt;" in html_text, "expected escaped <script>"
assert "中文" in html_text, "expected Chinese Unicode preserved"
assert "中文与English混合长日志条目" in html_text, "expected list-item truncation to reach second <ul> after comment"
assert "…</li>" in html_text, "expected truncated list item to end with ellipsis"
assert len(html_text.encode("utf-8")) > 3500, f"expected HTML near budget, got {len(html_text.encode('utf-8'))} bytes"

# Must parse cleanly wrapped inside Sparkle <description><![CDATA[...]]></description>
wrapped = (
    '<?xml version="1.0" encoding="utf-8"?>'
    '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">'
    '<channel><item>'
    f'<description><![CDATA[{html_text}]]></description>'
    '</item></channel></rss>'
)
ET.fromstring(wrapped)

assert "<!--" not in summary_text and "hidden internal comment" not in summary_text
assert not re.fullmatch(r"https?://\S+", summary_text.strip()), "summary must never be a bare URL"
assert "中文" in summary_text
assert "$(touch" in md_text, "literal shell text should stay intact in md"
PY

if command -v xmllint >/dev/null 2>&1; then
    python3 - "$OUT_4/notes.html" "$OUT_4/wrapped.xml" <<'PY'
import sys
html_text = open(sys.argv[1], "r", encoding="utf-8").read()
xml = (
    '<?xml version="1.0" encoding="utf-8"?>'
    '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">'
    '<channel><item>'
    f'<description><![CDATA[{html_text}]]></description>'
    '</item></channel></rss>\n'
)
open(sys.argv[2], "w", encoding="utf-8").write(xml)
PY
    xmllint --nonet --noout "$OUT_4/wrapped.xml" || fail "4: xmllint rejected wrapped hostile HTML"
fi

# Single gigantic line without spaces (>5000 UTF-8 bytes of Chinese) truncates cleanly on char boundary
SINGLE_HUGE="$TMP_DIR/single-huge.md"
python3 - "$SINGLE_HUGE" <<'PY'
import sys
open(sys.argv[1], "w", encoding="utf-8").write("超长中文无空格文本" * 600)
PY
OUT_4B="$TMP_DIR/out-4b"
bash "$RELEASE_NOTES_SCRIPT" --tag v1.0.1 --notes-file "$SINGLE_HUGE" \
    --output-html "$OUT_4B/notes.html" \
    --output-summary "$OUT_4B/notes.txt"
assert_no_control_chars_and_valid_utf8 "$OUT_4B/notes.html" 4096
assert_no_control_chars_and_valid_utf8 "$OUT_4B/notes.txt" 4000 4000

# Bare URL input (including uppercase >4000 bytes) produces footer in summary (never a bare URL)
BARE_URL_FILE="$TMP_DIR/bare-url.md"
printf 'https://example.com/release-notes\n' > "$BARE_URL_FILE"
OUT_4C="$TMP_DIR/out-4c"
bash "$RELEASE_NOTES_SCRIPT" --tag v1.0.2 --notes-file "$BARE_URL_FILE" --output-summary "$OUT_4C/notes.txt"
if grep -qiE '^https?://[^[:space:]]+$' "$OUT_4C/notes.txt"; then
    fail "4c: summary must never be a bare URL"
fi
grep -q "$FOOTER_EN" "$OUT_4C/notes.txt" || fail "4c: bare URL summary should fall back to footer"

BARE_UPPER_URL_FILE="$TMP_DIR/bare-upper-url.md"
python3 - "$BARE_UPPER_URL_FILE" <<'PY'
import sys
open(sys.argv[1], "w", encoding="utf-8").write("HTTPS://EXAMPLE.COM/" + ("A" * 4200) + "\n")
PY
OUT_4C2="$TMP_DIR/out-4c2"
bash "$RELEASE_NOTES_SCRIPT" --tag v1.0.2 --notes-file "$BARE_UPPER_URL_FILE" --output-summary "$OUT_4C2/notes.txt"
if grep -qiE '^https?://[^[:space:]]+$' "$OUT_4C2/notes.txt"; then
    fail "4c2: uppercase >4000-byte bare URL leaked into summary"
fi
grep -q "$FOOTER_EN" "$OUT_4C2/notes.txt" || fail "4c2: uppercase bare URL summary should fall back to footer"

# 4d: Multi-<ul> >4096-byte truncation preserves sections after the first <ul>
MULTI_UL_FILE="$TMP_DIR/multi-ul.md"
python3 - "$MULTI_UL_FILE" <<'PY'
import sys
lines = [
    "## Highlights",
    "- Faster startup and indexing",
    "- Lower idle memory usage",
    "",
    "## Bug Fixes",
    "- Fixed window placement after wake",
    "- Fixed shortcut recording focus",
    "",
    "## Performance & Details",
]
for i in range(60):
    lines.append(f"- Item {i}: " + ("优化长列表渲染性能与内存回收 " * 4))
open(sys.argv[1], "w", encoding="utf-8").write("\n".join(lines) + "\n")
PY
OUT_4D="$TMP_DIR/out-4d"
bash "$RELEASE_NOTES_SCRIPT" --tag v1.0.3 --notes-file "$MULTI_UL_FILE" --output-html "$OUT_4D/notes.html"
assert_no_control_chars_and_valid_utf8 "$OUT_4D/notes.html" 4096
python3 - "$OUT_4D/notes.html" <<'PY'
import sys, xml.etree.ElementTree as ET
html_text = open(sys.argv[1], "r", encoding="utf-8").read()
for expected in (
    "<h3>Highlights</h3>",
    "<li>Faster startup and indexing</li>",
    "<h3>Bug Fixes</h3>",
    "<li>Fixed window placement after wake</li>",
    "<h3>Performance &amp; Details</h3>",
    "…",
):
    assert expected in html_text, f"4d: missing {expected!r} in multi-ul HTML"
wrapped = (
    '<?xml version="1.0" encoding="utf-8"?>'
    '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">'
    f'<channel><item><description><![CDATA[{html_text}]]></description></item></channel></rss>'
)
ET.fromstring(wrapped)
PY

# 4e: Non-final block fitting without room for trailing <p>…</p> still emits clean ellipsis
BOUNDARY_FILE="$TMP_DIR/boundary.md"
python3 - "$BOUNDARY_FILE" <<'PY'
import sys
# <p>...</p> is 7 bytes overhead; 4081 + 7 = 4088 fits in 4095 without 11-byte "\n<p>…</p>"
open(sys.argv[1], "w", encoding="utf-8").write(("A" * 4081) + "\n\n## Dropped Section\n\n- Should not appear\n")
PY
OUT_4E="$TMP_DIR/out-4e"
bash "$RELEASE_NOTES_SCRIPT" --tag v1.0.4 --notes-file "$BOUNDARY_FILE" --output-html "$OUT_4E/notes.html"
assert_no_control_chars_and_valid_utf8 "$OUT_4E/notes.html" 4096
python3 - "$OUT_4E/notes.html" <<'PY'
import sys
html_text = open(sys.argv[1], "r", encoding="utf-8").read()
assert "…" in html_text, "4e: missing ellipsis at exact budget boundary"
assert "Dropped Section" not in html_text, "4e: dropped section unexpectedly appeared"
PY

# 4f: CRLF (\r\n) and lone CR (\r) normalize cleanly to LF across all 3 outputs
CRLF_FILE="$TMP_DIR/crlf.md"
python3 - "$CRLF_FILE" <<'PY'
import sys
raw = "## Heading 标题\r\n\r\n- First item 第一项\r- Second item 第二项\r\n- Third item\r\n\r\nParagraph line 1\rParagraph line 2\r\n"
open(sys.argv[1], "wb").write(raw.encode("utf-8"))
PY
OUT_4F="$TMP_DIR/out-4f"
bash "$RELEASE_NOTES_SCRIPT" --tag v1.0.5 --notes-file "$CRLF_FILE" \
    --output-md "$OUT_4F/notes.md" \
    --output-html "$OUT_4F/notes.html" \
    --output-summary "$OUT_4F/notes.txt"
python3 - "$OUT_4F/notes.md" "$OUT_4F/notes.html" "$OUT_4F/notes.txt" <<'PY'
import sys
for path in sys.argv[1:4]:
    raw = open(path, "rb").read()
    assert b"\r" not in raw, f"4f: raw CR byte found in {path}"
html_text = open(sys.argv[2], "r", encoding="utf-8").read()
for expected in (
    "<li>First item 第一项</li>",
    "<li>Second item 第二项</li>",
    "<li>Third item</li>",
):
    assert expected in html_text, f"4f: CRLF/CR normalization broke list structure: missing {expected!r}"
PY
pass "hostile chars, control bytes, Unicode, multi-ul/boundary/CRLF truncation, and bare-URL guard"

# --- Test 5: upload-r2-release.sh latest.json releaseNotes field ---
R2_DIR="$TMP_DIR/r2-test"
mkdir -p "$R2_DIR"
R2_DMG="$R2_DIR/modaBar-1.0.0-arm64.dmg"
printf 'fake-r2-dmg-payload' > "$R2_DMG"

# 5a: Without --release-notes-file, latest.json has NO releaseNotes key
bash "$UPLOAD_SCRIPT" --slug modabar --tag v1.0.0 --dmg "$R2_DMG" \
    --staging-dir "$R2_DIR/staging-none" --dry-run >/dev/null
jq -e 'has("releaseNotes") | not' "$R2_DIR/staging-none/latest.json" >/dev/null \
    || fail "5a: latest.json should omit releaseNotes when --release-notes-file is omitted"

# 5b: With hostile + >4500 byte --release-notes-file, latest.json is valid JSON <= 5120 bytes and sanitized
R2_NOTES="$R2_DIR/r2-hostile.txt"
python3 - "$R2_NOTES" <<'PY'
import sys
payload = 'Release "quoted" \\backslash\\ \x00\x07\x1b[32m 中文更新 <!-- comment -->\n' + ("长摘要内容A" * 500)
open(sys.argv[1], "wb").write(payload.encode("utf-8"))
PY
bash "$UPLOAD_SCRIPT" --slug modabar --tag v1.0.0 --dmg "$R2_DMG" \
    --release-notes-file "$R2_NOTES" \
    --staging-dir "$R2_DIR/staging-with" --dry-run >/dev/null
JSON_SIZE=$(file_size_bytes "$R2_DIR/staging-with/latest.json")
(( JSON_SIZE <= 5120 )) || fail "5b: latest.json too large: $JSON_SIZE bytes"
python3 - "$R2_DIR/staging-with/latest.json" <<'PY'
import json, sys
data = json.load(open(sys.argv[1], "r", encoding="utf-8"))
notes = data["releaseNotes"]
assert isinstance(notes, str) and notes
assert len(notes) <= 4000 and len(notes.encode("utf-8")) <= 4000
assert "<!--" not in notes
assert '"quoted"' in notes and "\\backslash\\" in notes
assert "中文更新" in notes
for ch in notes:
    code = ord(ch)
    assert not (code < 0x20 and ch not in ("\t", "\n")) and code != 0x7F, f"control char 0x{code:02x}"
PY
pass "upload-r2-release.sh omits releaseNotes when unset and safely sanitizes/caps it when provided"

# --- Test 6: publish.sh --notes-file safe invocation, standalone fallback, and draft retry ---
PUB_REPO="$TMP_DIR/pub-repo"
PUB_OUT="$TMP_DIR/pub-out"
PUB_SHIM="$TMP_DIR/pub-shims"
PUB_LOG="$TMP_DIR/pub-gh.log"
mkdir -p "$PUB_REPO/Resources" "$PUB_OUT" "$PUB_SHIM"
cat > "$PUB_REPO/Resources/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>modaBar</string>
  <key>CFBundleIdentifier</key><string>com.modainnovation.modabar</string>
  <key>CFBundleShortVersionString</key><string>1.0.0</string>
  <key>CFBundleVersion</key><string>1</string>
</dict></plist>
EOF
printf 'dmg-bytes' > "$PUB_OUT/modaBar-1.0.0-arm64.dmg"
printf '<rss/>' > "$PUB_OUT/appcast.xml"
PUB_DMG_SHA=$(compute_sha256 "$PUB_OUT/modaBar-1.0.0-arm64.dmg")
PUB_XML_SHA=$(compute_sha256 "$PUB_OUT/appcast.xml")

cat > "$PUB_SHIM/gh" <<'SHIM'
#!/bin/bash
printf '%s\n' "$*" >> "$MOCK_PUB_LOG"
if [[ "$1 $2" == "release view" && "$*" == *"--json isDraft"* ]]; then
    if [[ "${MOCK_DRAFT_STATE:-missing}" == "draft" ]]; then
        printf 'true\n'
        exit 0
    fi
    exit 1
fi
if [[ "$1 $2" == "release view" && "$*" == *"--json assets"* ]]; then
    printf '{"assets":[{"name":"modaBar-1.0.0-arm64.dmg","state":"uploaded","digest":"sha256:%s"},{"name":"appcast.xml","state":"uploaded","digest":"sha256:%s"}]}\n' \
        "$MOCK_DMG_SHA" "$MOCK_XML_SHA"
    exit 0
fi
exit 0
SHIM
chmod +x "$PUB_SHIM/gh"

PWN3="$TMP_DIR/pwned-publish"
mkdir -p "$PUB_REPO/notes"
# shellcheck disable=SC2016
printf 'Literal $(touch "%s") and `touch "%s"`\n' "$PWN3" "$PWN3" > "$PUB_REPO/notes/rel.md"

# 6a: Relative --notes-file resolved before cd and passed via --notes-file
: > "$PUB_LOG"
(
    cd "$PUB_REPO"
    PATH="$PUB_SHIM:$PATH" \
    MOCK_PUB_LOG="$PUB_LOG" \
    MOCK_DMG_SHA="$PUB_DMG_SHA" \
    MOCK_XML_SHA="$PUB_XML_SHA" \
    GITHUB_REF_NAME="v1.0.0" \
    MODA_OUTPUT_DIR="$PUB_OUT" \
    bash "$PUBLISH_SCRIPT" --notes-file "notes/rel.md"
)
[[ ! -e "$PWN3" ]] || fail "6a: publish.sh executed shell payload!"
grep -Fq "release create v1.0.0 --draft --verify-tag --title modaBar 1.0.0 --notes-file ${PUB_REPO}/notes/rel.md" "$PUB_LOG" \
    || fail "6a: publish.sh did not pass resolved --notes-file to gh release create"
grep -Fq " --notes " "$PUB_LOG" && fail "6a: publish.sh should use --notes-file, not --notes"

# 6b: Standalone publish.sh without --notes-file preserves --notes fallback
: > "$PUB_LOG"
(
    cd "$PUB_REPO"
    PATH="$PUB_SHIM:$PATH" \
    MOCK_PUB_LOG="$PUB_LOG" \
    MOCK_DMG_SHA="$PUB_DMG_SHA" \
    MOCK_XML_SHA="$PUB_XML_SHA" \
    GITHUB_REF_NAME="v1.0.0" \
    MODA_OUTPUT_DIR="$PUB_OUT" \
    MODA_RELEASE_NOTES="Standalone note" \
    bash "$PUBLISH_SCRIPT"
)
grep -Fq " --notes Standalone note" "$PUB_LOG" || fail "6b: standalone --notes fallback broken"

# 6c: Existing draft release retry skips release create
: > "$PUB_LOG"
(
    cd "$PUB_REPO"
    PATH="$PUB_SHIM:$PATH" \
    MOCK_PUB_LOG="$PUB_LOG" \
    MOCK_DRAFT_STATE="draft" \
    MOCK_DMG_SHA="$PUB_DMG_SHA" \
    MOCK_XML_SHA="$PUB_XML_SHA" \
    GITHUB_REF_NAME="v1.0.0" \
    MODA_OUTPUT_DIR="$PUB_OUT" \
    bash "$PUBLISH_SCRIPT" --notes-file "notes/rel.md"
)
grep -Fq "release create" "$PUB_LOG" && fail "6c: draft retry must not call gh release create"
grep -Fq "release edit v1.0.0 --draft=false --latest --verify-tag" "$PUB_LOG" || fail "6c: draft retry did not promote release"
pass "publish.sh uses resolved --notes-file safely, keeps --notes fallback, and preserves draft retry idempotency"

# --- Test 7: appcast.sh <description> injection + Ed25519 sign + verify-distribution.sh ---
if command -v plutil >/dev/null 2>&1 && command -v swift >/dev/null 2>&1 && command -v xmllint >/dev/null 2>&1; then
    AC_DIR="$TMP_DIR/appcast-test"
    AC_REPO="$AC_DIR/repo"
    AC_OUT="$AC_DIR/out"
    AC_SHIMS="$AC_DIR/shims"
    AC_SPARKLE="$AC_DIR/sparkle"
    mkdir -p "$AC_REPO/Resources" "$AC_OUT" "$AC_SHIMS" "$AC_SPARKLE/bin"

    PRIV_KEY="$AC_DIR/sparkle.ed25519"
    PUB_KEY=$(swift -e 'import Foundation; import CryptoKit
let k = Curve25519.Signing.PrivateKey()
try k.rawRepresentation.base64EncodedData().write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
print(k.publicKey.rawRepresentation.base64EncodedString(), terminator: "")' "$PRIV_KEY")

    cat > "$AC_REPO/Resources/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>modaBar</string>
  <key>CFBundleIdentifier</key><string>com.modainnovation.modabar</string>
  <key>CFBundleShortVersionString</key><string>1.0.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>SUFeedURL</key><string>https://dl.modainnovation.com/modabar/appcast.xml</string>
  <key>SUPublicEDKey</key><string>${PUB_KEY}</string>
</dict></plist>
EOF
    printf 'fake-appcast-dmg-bytes' > "$AC_OUT/modaBar-1.0.0-arm64.dmg"

    cat > "$AC_SHIMS/codesign" <<'SHIM'
#!/bin/bash
exit 0
SHIM
    cat > "$AC_SHIMS/hdiutil" <<'SHIM'
#!/bin/bash
if [[ "${1:-}" == "attach" ]]; then
    mp=""; prev=""
    for a in "$@"; do [[ "$prev" == "-mountpoint" ]] && mp="$a"; prev="$a"; done
    mkdir -p "$mp/modaBar.app/Contents"
    cp "$MOCK_MOUNT_PLIST" "$mp/modaBar.app/Contents/Info.plist"
fi
exit 0
SHIM
    cat > "$AC_SPARKLE/bin/sign_update" <<'SHIM'
#!/bin/bash
set -euo pipefail

# Prevent CI runner environment (e.g., GITHUB_REPOSITORY=ModaInnovation/.github) from leaking into fixtures.
unset GITHUB_REPOSITORY GH_REPO GITHUB_REF_NAME R2_APP_SLUG MODA_R2_APP_SLUG
unset MODA_RELEASE_TAG MODA_PREVIOUS_RELEASE_TAG
unset MODA_RELEASE_NOTES MODA_RELEASE_NOTES_FILE MODA_RELEASE_NOTES_HTML_FILE MODA_RELEASE_NOTES_SUMMARY_FILE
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
    chmod +x "$AC_SHIMS/codesign" "$AC_SHIMS/hdiutil" "$AC_SPARKLE/bin/sign_update"

    # 7a: Omitted --release-notes-html produces no <description>
    (
        cd "$AC_REPO"
        PATH="$AC_SHIMS:$PATH" \
        GITHUB_REPOSITORY="ModaInnovation/modabar" \
        GH_REPO="ModaInnovation/modabar" \
        MOCK_MOUNT_PLIST="$AC_REPO/Resources/Info.plist" \
        MODA_OUTPUT_DIR="$AC_OUT" \
        bash "$APPCAST_SCRIPT" --key "$PRIV_KEY" --sparkle-dir "$AC_SPARKLE" >/dev/null
    )
    grep -q '<description>' "$AC_OUT/appcast.xml" && fail "7a: unexpected <description> when flag omitted"

    # 7b: Hostile generated HTML + raw HTML with literal ']]>' both produce valid signed XML
    RAW_CDATA_HTML="$AC_DIR/raw-cdata.html"
    printf '<p>Split ]]> safely &amp; 中文</p>\n' > "$RAW_CDATA_HTML"
    for html_case in "$OUT_4/notes.html" "$RAW_CDATA_HTML"; do
        (
            cd "$AC_REPO"
            PATH="$AC_SHIMS:$PATH" \
            GITHUB_REPOSITORY="ModaInnovation/modabar" \
            GH_REPO="ModaInnovation/modabar" \
            MOCK_MOUNT_PLIST="$AC_REPO/Resources/Info.plist" \
            MODA_OUTPUT_DIR="$AC_OUT" \
            bash "$APPCAST_SCRIPT" --key "$PRIV_KEY" --sparkle-dir "$AC_SPARKLE" \
                --release-notes-html "$html_case" >/dev/null
        )
        xmllint --nonet --noout "$AC_OUT/appcast.xml" || fail "7b: invalid appcast.xml for $html_case"
        xmllint --nonet --noout "$AC_OUT/appcast-r2.xml" || fail "7b: invalid appcast-r2.xml for $html_case"
        grep -q '<description><!\[CDATA\[' "$AC_OUT/appcast.xml" || fail "7b: missing <description> in appcast.xml"
        grep -q '<description><!\[CDATA\[' "$AC_OUT/appcast-r2.xml" || fail "7b: missing <description> in appcast-r2.xml"
        grep -q '<!-- sparkle-signatures:' "$AC_OUT/appcast-r2.xml" || fail "7b: missing feed signature"
    done

    # Verify generated signed appcast-r2.xml passes verify-distribution.sh end-to-end
    cat > "$AC_SHIMS/gh" <<'SHIM'
#!/bin/bash
dmg_sha=$(shasum -a 256 "$MOCK_DMG_FILE" | awk '{print tolower($1)}')
printf '{"assets":[{"name":"modaBar-1.0.0-arm64.dmg","digest":"sha256:%s"}]}\n' "$dmg_sha"
SHIM
    cat > "$AC_SHIMS/curl" <<'SHIM'
#!/bin/bash
out=""; url=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        -o) out=$2; shift 2 ;;
        -w|--proto|--proto-redir|--max-time) shift 2 ;;
        -*) shift ;;
        *) url=$1; shift ;;
    esac
done
case "$url" in
    *appcast.xml) cp "$MOCK_R2_APPCAST_FILE" "$out" ;;
    *) cp "$MOCK_DMG_FILE" "$out" ;;
esac
printf '%s' "$url"
SHIM
    chmod +x "$AC_SHIMS/gh" "$AC_SHIMS/curl"
    (
        cd "$AC_REPO"
        PATH="$AC_SHIMS:$PATH" \
        GITHUB_REPOSITORY="ModaInnovation/modabar" \
        GH_REPO="ModaInnovation/modabar" \
        MOCK_R2_APPCAST_FILE="$AC_OUT/appcast-r2.xml" \
        MOCK_DMG_FILE="$AC_OUT/modaBar-1.0.0-arm64.dmg" \
        bash "$VERIFY_SCRIPT" v1.0.0 >/dev/null
    ) || fail "7b: verify-distribution.sh rejected signed appcast-r2.xml with <description>"

    # 7c: Raw <!DOCTYPE inside --release-notes-html must be rejected fail-closed
    BAD_HTML="$AC_DIR/bad-doctype.html"
    printf '<!DOCTYPE html><p>nope</p>\n' > "$BAD_HTML"
    if (
        cd "$AC_REPO"
        PATH="$AC_SHIMS:$PATH" \
        GITHUB_REPOSITORY="ModaInnovation/modabar" \
        GH_REPO="ModaInnovation/modabar" \
        MOCK_MOUNT_PLIST="$AC_REPO/Resources/Info.plist" \
        MODA_OUTPUT_DIR="$AC_OUT" \
        bash "$APPCAST_SCRIPT" --key "$PRIV_KEY" --sparkle-dir "$AC_SPARKLE" \
            --release-notes-html "$BAD_HTML" >/dev/null 2>&1
    ); then
        fail "7c: appcast.sh accepted raw <!DOCTYPE in --release-notes-html"
    fi
    pass "appcast.sh injects CDATA <description> (incl. ]]> split), signs validly, rejects <!DOCTYPE, and passes verify-distribution.sh"
else
    echo "SKIP: appcast.sh macOS integration test (plutil/swift/xmllint not all available)"
fi

echo "ALL RELEASE NOTES TESTS PASSED"
