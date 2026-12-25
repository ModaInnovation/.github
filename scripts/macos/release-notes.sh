#!/bin/bash
set -euo pipefail

# Generate sanitized macOS release notes across GitHub Releases, Sparkle appcast.xml,
# and Cloudflare R2 latest.json using Bash + Python 3 stdlib (zero external deps).
# Source priority:
#   1. Explicit --notes-file / MODA_RELEASE_NOTES_FILE or non-empty MODA_RELEASE_NOTES
#   2. Annotated Git tag body (git cat-file -t == "tag" ONLY; lightweight tags ignored)
#   3. GitHub Release Notes API (repos/<repo>/releases/generate-notes)
#   4. git log <prev_tag>..HEAD --no-merges (or last 20 non-merge commits on first tag)
#   5. Concise bilingual system-requirements footer (appended once, or alone if empty)

usage() {
    cat <<'EOF'
Usage: release-notes.sh [options]

Options:
  --tag <tag>              Release tag (default: $MODA_RELEASE_TAG or $GITHUB_REF_NAME)
  --repo <owner/repo>      GitHub repository (default: $GITHUB_REPOSITORY or $GH_REPO)
  --previous-tag <tag>     Optional previous release tag (default: $MODA_PREVIOUS_RELEASE_TAG)
  --notes-file <path>      Explicit notes file override (default: $MODA_RELEASE_NOTES_FILE)
  --output-md <path>       Write full Markdown notes for GitHub Release
  --output-html <path>     Write sanitized HTML fragment (<= 4096 UTF-8 bytes) for Sparkle appcast
  --output-summary <path>  Write sanitized summary (<= 4000 UTF-8 bytes/chars) for R2 latest.json
  -h, --help               Show this help message
EOF
}

die() {
    echo "Error: $*" >&2
    exit 1
}

tag="${MODA_RELEASE_TAG:-${GITHUB_REF_NAME:-}}"
repo="${GITHUB_REPOSITORY:-${GH_REPO:-}}"
previous_tag="${MODA_PREVIOUS_RELEASE_TAG:-}"
notes_file="${MODA_RELEASE_NOTES_FILE:-}"
output_md=""
output_html=""
output_summary=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --tag) tag=${2:?Missing value for --tag}; shift 2 ;;
        --repo) repo=${2:?Missing value for --repo}; shift 2 ;;
        --previous-tag) previous_tag=${2:?Missing value for --previous-tag}; shift 2 ;;
        --notes-file) notes_file=${2:?Missing value for --notes-file}; shift 2 ;;
        --output-md) output_md=${2:?Missing value for --output-md}; shift 2 ;;
        --output-html) output_html=${2:?Missing value for --output-html}; shift 2 ;;
        --output-summary) output_summary=${2:?Missing value for --output-summary}; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) die "Unknown option: $1" ;;
    esac
done

validate_tag() {
    local label=$1 val=$2
    [[ -z "$val" ]] && return 0
    if [[ "$val" == "." || "$val" == *"/"* || "$val" == *".."* || "$val" =~ [[:space:]] ]]; then
        die "Invalid ${label}: ${val}"
    fi
}

validate_tag "tag" "$tag"
validate_tag "previous-tag" "$previous_tag"

if [[ -n "$notes_file" && ! -f "$notes_file" ]]; then
    die "Notes file not found: ${notes_file}"
fi

command -v python3 >/dev/null 2>&1 || die "python3 is required."

python3 - "$tag" "$repo" "$previous_tag" "$notes_file" "$output_md" "$output_html" "$output_summary" <<'PY'
import html
import os
import re
import shutil
import subprocess
import sys
from typing import Callable, List, Optional, Tuple

FOOTER_EN = "For Macs with Apple silicon running macOS 15 or later."
FOOTER_ZH = "适用于 Apple 芯片 Mac，需 macOS 15 或更新版本。"
FOOTER = f"{FOOTER_EN}\n\n{FOOTER_ZH}"

# Keep file contents <= 4095 / 3999 bytes so even with trailing '\n' on disk
# the file stays strictly <= 4096 / 4000 UTF-8 bytes.
HTML_CONTENT_MAX_BYTES = 4095
SUMMARY_CONTENT_MAX_BYTES = 3999
SUMMARY_CONTENT_MAX_CHARS = 3999

ANSI_CSI_RE = re.compile(r"\x1b\[[0-9;?]*[ -/]*[@-~]")
HTML_COMMENT_RE = re.compile(r"<!--.*?-->", re.DOTALL)
FULL_CHANGELOG_RE = re.compile(r"^\s*\*\*Full Changelog\*\*:\s*https?://\S+\s*$", re.IGNORECASE)
BARE_URL_RE = re.compile(r"^\s*https?://\S+\s*$", re.IGNORECASE)
REPO_RE = re.compile(r"^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$")
SEMVER_RE = re.compile(r"^v(\d+)\.(\d+)\.(\d+)(?:-(.+))?$")
SIG_BLOCK_RE = re.compile(r"(?:^|\n)-----BEGIN (?:PGP|SSH) SIGNATURE-----")
HEADING_RE = re.compile(r"^#{1,6}\s+(.+?)\s*#*$")
LIST_ITEM_RE = re.compile(r"^\s*[-*+]\s+(.+)$")
INLINE_CODE_RE = re.compile(r"`([^`\n]+)`")
INLINE_BOLD_RE = re.compile(r"\*\*([^*\n]+)\*\*")


def utf8_len(text: str) -> int:
    return len(text.encode("utf-8"))


def validate_tag_str(label: str, val: str) -> None:
    if not val:
        return
    if val == "." or "/" in val or ".." in val:
        raise SystemExit(f"Error: Invalid {label}: {val!r}")
    if any(ch.isspace() or ord(ch) < 0x20 or ord(ch) == 0x7F for ch in val):
        raise SystemExit(f"Error: Invalid {label}: {val!r}")


def sanitize_text(raw: str) -> str:
    text = raw.replace("\r\n", "\n").replace("\r", "\n")
    text = ANSI_CSI_RE.sub("", text)
    cleaned_chars: List[str] = []
    for ch in text:
        code = ord(ch)
        if code < 0x20 and ch not in ("\t", "\n"):
            continue
        if code == 0x7F or code in (0xFFFE, 0xFFFF) or 0xD800 <= code <= 0xDFFF:
            continue
        cleaned_chars.append(ch)
    text = "".join(cleaned_chars)
    lines = [line.rstrip(" \t") for line in text.split("\n")]
    text = "\n".join(lines)
    text = re.sub(r"\n{3,}", "\n\n", text)
    return text.strip()


def run_cmd(
    args: List[str],
    env: Optional[dict] = None,
    timeout: int = 30,
) -> Optional[subprocess.CompletedProcess]:
    try:
        return subprocess.run(
            args,
            shell=False,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
            timeout=timeout,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return None


def is_git_repo() -> bool:
    if not shutil.which("git"):
        return False
    res = run_cmd(["git", "rev-parse", "--git-dir"])
    return res is not None and res.returncode == 0


def read_annotated_tag_body(tag_name: str) -> str:
    if not tag_name:
        return ""
    ref = f"refs/tags/{tag_name}"
    type_res = run_cmd(["git", "cat-file", "-t", ref])
    if type_res is None or type_res.returncode != 0:
        return ""
    # Lightweight tags resolve to "commit" and must NEVER be treated as release notes.
    obj_type = type_res.stdout.decode("utf-8", errors="replace").strip()
    if obj_type != "tag":
        return ""
    body_res = run_cmd(["git", "cat-file", "tag", ref])
    if body_res is None or body_res.returncode != 0:
        return ""
    raw_obj = body_res.stdout.decode("utf-8", errors="replace")
    parts = raw_obj.replace("\r\n", "\n").split("\n\n", 1)
    if len(parts) < 2:
        return ""
    body = parts[1]
    sig_match = SIG_BLOCK_RE.search(body)
    if sig_match:
        body = body[: sig_match.start()]
    return sanitize_text(body)


def parse_semver(tag_name: str) -> Optional[Tuple[int, int, int, int, str]]:
    m = SEMVER_RE.match(tag_name)
    if not m:
        return None
    major = int(m.group(1))
    minor = int(m.group(2))
    patch = int(m.group(3))
    pre = m.group(4)
    # Stable releases (pre is None) sort above prereleases for the same X.Y.Z.
    return (major, minor, patch, 1 if pre is None else 0, pre or "")


def resolve_target_ref(tag_name: str) -> Optional[str]:
    if tag_name:
        ref = f"refs/tags/{tag_name}^{{commit}}"
        res = run_cmd(["git", "rev-parse", "--verify", "--quiet", ref])
        if res is not None and res.returncode == 0:
            return ref
    head_res = run_cmd(["git", "rev-parse", "--verify", "--quiet", "HEAD"])
    if head_res is not None and head_res.returncode == 0:
        return "HEAD"
    return None


def resolve_previous_tag(
    tag_name: str,
    explicit_prev: str,
    in_git: bool,
    target_ref: Optional[str],
) -> str:
    if explicit_prev and explicit_prev != tag_name:
        return explicit_prev
    if not in_git or not target_ref:
        return ""
    merged_res = run_cmd(["git", "tag", "--merged", target_ref])
    if merged_res is not None and merged_res.returncode == 0:
        candidates = [
            line.strip()
            for line in merged_res.stdout.decode("utf-8", errors="replace").splitlines()
            if line.strip() and line.strip() != tag_name
        ]
        target_ver = parse_semver(tag_name) if tag_name else None
        if target_ver is not None:
            target_is_stable = target_ver[3] == 1
            eligible: List[Tuple[Tuple[int, int, int, int, str], str]] = []
            for cand in candidates:
                ver = parse_semver(cand)
                if ver is None:
                    continue
                if target_is_stable and ver[3] == 0:
                    continue
                if ver < target_ver:
                    eligible.append((ver, cand))
            if eligible:
                eligible.sort(key=lambda item: item[0])
                return eligible[-1][1]
        else:
            stable_cands: List[Tuple[Tuple[int, int, int, int, str], str]] = []
            pre_cands: List[Tuple[Tuple[int, int, int, int, str], str]] = []
            for cand in candidates:
                ver = parse_semver(cand)
                if ver is None:
                    continue
                if ver[3] == 1:
                    stable_cands.append((ver, cand))
                else:
                    pre_cands.append((ver, cand))
            if stable_cands:
                stable_cands.sort(key=lambda item: item[0])
                return stable_cands[-1][1]
            if pre_cands:
                pre_cands.sort(key=lambda item: item[0])
                return pre_cands[-1][1]

    desc_cmd = ["git", "describe", "--tags", "--abbrev=0"]
    if tag_name:
        desc_cmd.extend(["--exclude", tag_name])
    desc_cmd.append(f"{target_ref}^")
    desc_res = run_cmd(desc_cmd)
    if desc_res is not None and desc_res.returncode == 0:
        cand = desc_res.stdout.decode("utf-8", errors="replace").strip()
        if cand and cand != tag_name:
            return cand
    return ""


def has_substantive_notes(text: str) -> bool:
    stripped = HTML_COMMENT_RE.sub("", text)
    for raw_line in stripped.splitlines():
        line = raw_line.strip()
        if not line:
            continue
        if FULL_CHANGELOG_RE.match(line) or BARE_URL_RE.match(line):
            continue
        return True
    return False


def fetch_github_generated_notes(tag_name: str, repo_name: str, prev_tag: str) -> str:
    if not tag_name or not REPO_RE.fullmatch(repo_name) or not shutil.which("gh"):
        return ""
    cmd = [
        "gh",
        "api",
        "--method",
        "POST",
        f"repos/{repo_name}/releases/generate-notes",
        "-f",
        f"tag_name={tag_name}",
    ]
    if prev_tag and prev_tag != tag_name:
        cmd.extend(["-f", f"previous_tag_name={prev_tag}"])
    cmd.extend(["--jq", ".body"])

    gh_env = os.environ.copy()
    gh_env["GH_PROMPT_DISABLED"] = "1"
    res = run_cmd(cmd, env=gh_env, timeout=30)
    if res is None or res.returncode != 0:
        sys.stderr.write("release-notes: GitHub generate-notes API unavailable; falling back to git log.\n")
        return ""
    body = sanitize_text(res.stdout.decode("utf-8", errors="replace"))
    if not body or body == "null":
        return ""
    if not has_substantive_notes(body):
        sys.stderr.write("release-notes: GitHub generate-notes returned no substantive entries; falling back to git log.\n")
        return ""
    return body


def read_git_log_notes(target_ref: Optional[str], prev_tag: str) -> str:
    if not target_ref:
        return ""
    has_prev = False
    if prev_tag:
        prev_res = run_cmd(["git", "rev-parse", "--verify", "--quiet", f"refs/tags/{prev_tag}^{{commit}}"])
        has_prev = prev_res is not None and prev_res.returncode == 0
    if has_prev:
        range_spec = f"refs/tags/{prev_tag}..{target_ref}"
        cap = 25
    else:
        range_spec = target_ref
        cap = 20
    res = run_cmd(
        ["git", "log", range_spec, "--no-merges", f"--max-count={cap + 10}", "--pretty=format:%s"]
    )
    if res is None or res.returncode != 0:
        return ""
    bullets: List[str] = []
    for raw_line in res.stdout.decode("utf-8", errors="replace").splitlines():
        subj = sanitize_text(raw_line)
        subj = re.sub(r"\s+", " ", subj).strip()
        if not subj:
            continue
        bullets.append(f"- {subj}")
        if len(bullets) >= cap:
            break
    if not bullets:
        return ""
    return "## What's New\n\n" + "\n".join(bullets)


def append_footer_once(body: str) -> str:
    if not body:
        return FOOTER
    if FOOTER_EN in body and FOOTER_ZH in body:
        return body
    return f"{body}\n\n{FOOTER}"


def render_inline(raw_text: str) -> str:
    # Escape everything first so <script>, <style>, <iframe>, <!DOCTYPE, <!ENTITY, ]]> are impossible.
    escaped = html.escape(raw_text, quote=True)
    code_tokens: List[str] = []

    def stash_code(match: re.Match) -> str:
        idx = len(code_tokens)
        code_tokens.append(f"<code>{match.group(1)}</code>")
        return f"\x00C{idx}\x00"

    # Raw text is already sanitized of \x00, so placeholder tokens cannot collide.
    with_stashed = INLINE_CODE_RE.sub(stash_code, escaped)
    with_bold = INLINE_BOLD_RE.sub(r"<strong>\1</strong>", with_stashed)
    for idx, token_html in enumerate(code_tokens):
        with_bold = with_bold.replace(f"\x00C{idx}\x00", token_html)
    return with_bold


def parse_blocks(md_text: str) -> List[Tuple[str, object]]:
    cleaned = sanitize_text(HTML_COMMENT_RE.sub("", md_text))
    if not cleaned:
        return []
    blocks: List[Tuple[str, object]] = []
    para_lines: List[str] = []
    list_items: List[str] = []

    def flush_para() -> None:
        if para_lines:
            blocks.append(("p", " ".join(para_lines)))
            para_lines.clear()

    def flush_list() -> None:
        if list_items:
            blocks.append(("ul", list(list_items)))
            list_items.clear()

    for raw_line in cleaned.split("\n"):
        line = raw_line.strip()
        if not line:
            flush_para()
            flush_list()
            continue
        heading_match = HEADING_RE.match(line)
        if heading_match:
            flush_para()
            flush_list()
            blocks.append(("h", heading_match.group(1).strip()))
            continue
        list_match = LIST_ITEM_RE.match(raw_line)
        if list_match:
            flush_para()
            list_items.append(list_match.group(1).strip())
            continue
        flush_list()
        para_lines.append(line)

    flush_para()
    flush_list()
    return blocks


def truncate_raw_for_wrap(
    raw: str,
    wrap_fn: Callable[[str], str],
    budget: int,
    force_ellipsis: bool = False,
) -> str:
    if force_ellipsis:
        with_ellipsis = wrap_fn(raw.rstrip() + "…")
        if utf8_len(with_ellipsis) <= budget:
            return with_ellipsis
    else:
        full = wrap_fn(raw)
        if utf8_len(full) <= budget:
            return full
    lo = 0
    hi = len(raw)
    best = ""
    while lo <= hi:
        mid = (lo + hi) // 2
        candidate = wrap_fn(raw[:mid].rstrip() + "…")
        if utf8_len(candidate) <= budget:
            best = candidate
            lo = mid + 1
        else:
            hi = mid - 1
    if not best:
        return ""
    # Prefer an ASCII whitespace boundary in the final 20% for cleaner truncation.
    k = max(0, lo - 1)
    if k > 0:
        win_start = int(k * 0.8)
        space_pos = max(raw.rfind(" ", win_start, k), raw.rfind("\t", win_start, k))
        if space_pos > 0:
            snapped = wrap_fn(raw[:space_pos].rstrip() + "…")
            if utf8_len(snapped) <= budget:
                return snapped
    return best


def render_block_full(block: Tuple[str, object]) -> str:
    kind, payload = block
    if kind == "h":
        return f"<h3>{render_inline(str(payload))}</h3>"
    if kind == "p":
        return f"<p>{render_inline(str(payload))}</p>"
    items = [f"<li>{render_inline(str(item))}</li>" for item in payload]  # type: ignore[union-attr]
    return "<ul>\n" + "\n".join(items) + "\n</ul>"


def build_html(md_text: str) -> str:
    blocks = parse_blocks(md_text)
    if not blocks:
        blocks = [("p", FOOTER_EN), ("p", FOOTER_ZH)]
    full_html = "\n".join(render_block_full(b) for b in blocks)
    assert "]]>" not in full_html
    if utf8_len(full_html) <= HTML_CONTENT_MAX_BYTES:
        return full_html

    ellipsis_block = "<p>…</p>"
    ellipsis_bytes = utf8_len("\n" + ellipsis_block)
    parts: List[str] = []
    used = 0

    for block in blocks:
        kind, payload = block
        sep = "\n" if parts else ""
        sep_bytes = len(sep)
        if kind in ("h", "p"):
            raw_text = str(payload)
            tag_name = "h3" if kind == "h" else "p"
            rendered = f"<{tag_name}>{render_inline(raw_text)}</{tag_name}>"
            if used + sep_bytes + utf8_len(rendered) + ellipsis_bytes <= HTML_CONTENT_MAX_BYTES:
                parts.append(rendered)
                used += sep_bytes + utf8_len(rendered)
                continue
            if kind == "h" and parts:
                if used + ellipsis_bytes <= HTML_CONTENT_MAX_BYTES:
                    parts.append(ellipsis_block)
                    used += ellipsis_bytes
                break
            rem = HTML_CONTENT_MAX_BYTES - used - sep_bytes
            trunc = truncate_raw_for_wrap(
                raw_text,
                lambda s, t=tag_name: f"<{t}>{render_inline(s)}</{t}>",
                rem,
                force_ellipsis=True,
            )
            if trunc and (not parts or rem >= 32):
                parts.append(trunc)
                used += sep_bytes + utf8_len(trunc)
            elif parts and used + ellipsis_bytes <= HTML_CONTENT_MAX_BYTES:
                parts.append(ellipsis_block)
                used += ellipsis_bytes
            break

        items = [str(item) for item in payload]  # type: ignore[union-attr]
        ul_open = "<ul>\n"
        ul_close = "\n</ul>"
        min_ul_overhead = utf8_len(ul_open + ul_close) + ellipsis_bytes
        if used + sep_bytes + min_ul_overhead > HTML_CONTENT_MAX_BYTES:
            if parts and used + ellipsis_bytes <= HTML_CONTENT_MAX_BYTES:
                parts.append(ellipsis_block)
                used += ellipsis_bytes
            break
        li_parts: List[str] = []
        li_used = 0
        list_truncated = False
        inline_ellipsis = False
        for item in items:
            li_sep = "\n" if li_parts else ""
            li_html = f"<li>{render_inline(item)}</li>"
            projected = (
                used
                + sep_bytes
                + len(ul_open)
                + li_used
                + len(li_sep)
                + utf8_len(li_html)
                + len(ul_close)
                + ellipsis_bytes
            )
            if projected <= HTML_CONTENT_MAX_BYTES:
                li_parts.append(li_html)
                li_used += len(li_sep) + utf8_len(li_html)
                continue
            list_truncated = True
            rem_li = (
                HTML_CONTENT_MAX_BYTES
                - used
                - sep_bytes
                - len(ul_open)
                - li_used
                - len(li_sep)
                - len(ul_close)
            )
            trunc_li = truncate_raw_for_wrap(
                item,
                lambda s: f"<li>{render_inline(s)}</li>",
                rem_li,
                force_ellipsis=True,
            )
            if trunc_li and (not li_parts or rem_li >= 32):
                li_parts.append(trunc_li)
                inline_ellipsis = True
            break
        if not list_truncated:
            ul_html = ul_open + "\n".join(li_parts) + ul_close
            parts.append(ul_html)
            used += sep_bytes + utf8_len(ul_html)
            continue
        if li_parts:
            ul_html = ul_open + "\n".join(li_parts) + ul_close
            parts.append(ul_html)
            used += sep_bytes + utf8_len(ul_html)
            if not inline_ellipsis and used + ellipsis_bytes <= HTML_CONTENT_MAX_BYTES:
                parts.append(ellipsis_block)
                used += ellipsis_bytes
        elif parts and used + ellipsis_bytes <= HTML_CONTENT_MAX_BYTES:
            parts.append(ellipsis_block)
            used += ellipsis_bytes
        break

    result = "\n".join(parts)
    if not result:
        result = ellipsis_block
    assert "]]>" not in result
    assert utf8_len(result) <= HTML_CONTENT_MAX_BYTES
    return result


def build_summary(md_text: str) -> str:
    cleaned = sanitize_text(HTML_COMMENT_RE.sub("", md_text))
    if not cleaned:
        return FOOTER
    lines = cleaned.split("\n")
    filtered = [
        line
        for line in lines
        if not FULL_CHANGELOG_RE.match(line) and not BARE_URL_RE.match(line)
    ]
    summary = sanitize_text("\n".join(filtered))
    if not summary or BARE_URL_RE.match(summary):
        return FOOTER

    if utf8_len(summary) > SUMMARY_CONTENT_MAX_BYTES or len(summary) > SUMMARY_CONTENT_MAX_CHARS:
        kept: List[str] = []
        for line in summary.split("\n"):
            cand_lines = kept + [line]
            cand = "\n".join(cand_lines) + "\n…"
            if utf8_len(cand) <= SUMMARY_CONTENT_MAX_BYTES and len(cand) <= SUMMARY_CONTENT_MAX_CHARS:
                kept.append(line)
            else:
                break
        if kept:
            summary = "\n".join(kept).rstrip() + "\n…"
        else:
            first_line = summary.split("\n", 1)[0]
            lo = 0
            hi = len(first_line)
            best = "…"
            while lo <= hi:
                mid = (lo + hi) // 2
                cand = first_line[:mid].rstrip() + "…"
                if utf8_len(cand) <= SUMMARY_CONTENT_MAX_BYTES and len(cand) <= SUMMARY_CONTENT_MAX_CHARS:
                    best = cand
                    lo = mid + 1
                else:
                    hi = mid - 1
            k = max(0, lo - 1)
            if k > 0:
                win_start = int(k * 0.8)
                space_pos = max(first_line.rfind(" ", win_start, k), first_line.rfind("\t", win_start, k))
                if space_pos > 0:
                    snapped = first_line[:space_pos].rstrip() + "…"
                    if utf8_len(snapped) <= SUMMARY_CONTENT_MAX_BYTES and len(snapped) <= SUMMARY_CONTENT_MAX_CHARS:
                        best = snapped
            summary = best

    if BARE_URL_RE.match(summary.rstrip("…").strip()):
        return FOOTER
    assert utf8_len(summary) <= 4000 and len(summary) <= 4000
    return summary


def write_output(path: str, content: str) -> None:
    parent = os.path.dirname(os.path.abspath(path))
    if parent:
        os.makedirs(parent, exist_ok=True)
    with open(path, "w", encoding="utf-8", newline="\n") as fh:
        fh.write(content + "\n")


def main() -> int:
    tag_name, repo_name, explicit_prev, notes_path, out_md, out_html, out_summary = sys.argv[1:8]
    validate_tag_str("tag", tag_name)
    validate_tag_str("previous-tag", explicit_prev)

    body = ""
    # Priority 1: explicit --notes-file or MODA_RELEASE_NOTES env var.
    if notes_path:
        with open(notes_path, "rb") as fh:
            body = sanitize_text(fh.read().decode("utf-8", errors="replace"))
    elif os.environ.get("MODA_RELEASE_NOTES"):
        body = sanitize_text(os.environ["MODA_RELEASE_NOTES"])

    in_git = False
    target_ref: Optional[str] = None
    prev_tag = ""

    # Priority 2: annotated Git tag body only (never lightweight tag commits).
    if not body:
        in_git = is_git_repo()
        if in_git and tag_name:
            body = read_annotated_tag_body(tag_name)

    if not body:
        target_ref = resolve_target_ref(tag_name) if in_git else None
        prev_tag = resolve_previous_tag(tag_name, explicit_prev, in_git, target_ref)
        # Priority 3: GitHub Release Notes API (quietly fail over on error/offline).
        body = fetch_github_generated_notes(tag_name, repo_name, prev_tag)

    # Priority 4: git log fallback.
    if not body and in_git:
        body = read_git_log_notes(target_ref, prev_tag)

    # Priority 5: bilingual system-requirements footer (once, or alone if no notes/commits).
    full_md = append_footer_once(body)

    if not out_md and not out_html and not out_summary:
        sys.stdout.write(full_md + "\n")
        return 0
    if out_md:
        write_output(out_md, full_md)
    if out_html:
        write_output(out_html, build_html(full_md))
    if out_summary:
        write_output(out_summary, build_summary(full_md))
    return 0


raise SystemExit(main())
PY
