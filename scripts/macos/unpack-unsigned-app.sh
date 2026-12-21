#!/bin/bash
set -euo pipefail
umask 077

# 校验构建 Job 产出的未签名应用归档 SHA-256 并安全解包（防路径穿越、越界软硬链及特殊设备文件）。

usage() {
    cat <<'EOF'
用法: unpack-unsigned-app.sh --archive <path> --sha256 <hex64> --dest <dir> [--app-name <name>]
EOF
}

archive=""
expected_sha256=""
dest=""
app_name="${MODA_APP_NAME:-}"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --archive) archive=${2:?缺少 --archive 参数}; shift 2 ;;
        --sha256) expected_sha256=${2:?缺少 --sha256 参数}; shift 2 ;;
        --dest) dest=${2:?缺少 --dest 参数}; shift 2 ;;
        --app-name) app_name=${2:?缺少 --app-name 参数}; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "未知参数：$1" >&2; exit 1 ;;
    esac
done

if [[ -z "$app_name" ]]; then
    SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
    # shellcheck source=lib.sh
    source "$SCRIPT_DIR/lib.sh"
    moda_load_config
    app_name="$MODA_APP_NAME"
fi

if [[ ! "$app_name" =~ ^[A-Za-z0-9._-]+$ || "$app_name" == *".."* ]]; then
    echo "无效的应用名称：$app_name" >&2
    exit 1
fi

expected_sha256=$(printf '%s' "$expected_sha256" | tr '[:upper:]' '[:lower:]')
if [[ ! "$expected_sha256" =~ ^[0-9a-f]{64}$ ]]; then
    echo "无效的预期 SHA-256：$expected_sha256" >&2
    exit 1
fi

if [[ -z "$archive" || ! -f "$archive" || -L "$archive" ]]; then
    echo "未找到合法的未签名应用归档：$archive" >&2
    exit 1
fi

if [[ -z "$dest" ]]; then
    echo "缺少 --dest 参数。" >&2
    exit 1
fi

actual_sha256=$(shasum -a 256 "$archive" | awk '{print tolower($1)}')
if [[ "$actual_sha256" != "$expected_sha256" ]]; then
    echo "未签名应用归档 SHA-256 校验失败：预期=${expected_sha256} 实际=${actual_sha256}" >&2
    exit 1
fi

command -v python3 >/dev/null 2>&1 || { echo "缺少 python3。" >&2; exit 1; }

mkdir -p "$dest"
rm -rf -- "${dest:?}/${app_name}.app"

python3 - "$archive" "$dest" "${app_name}.app" <<'PY'
import inspect
import posixpath
import sys
import tarfile

archive_path, dest_dir, bundle_root = sys.argv[1:4]

def normalize_member_path(raw: str) -> str:
    if "\x00" in raw or "\\" in raw:
        raise SystemExit(f"归档成员包含非法字符：{raw!r}")
    stripped = raw
    while stripped.startswith("./"):
        stripped = stripped[2:]
    if stripped.startswith("/") or stripped == "":
        raise SystemExit(f"归档成员禁止绝对或空路径：{raw!r}")
    parts = [p for p in stripped.split("/") if p != ""]
    if any(p in (".", "..") for p in parts):
        raise SystemExit(f"归档成员包含路径穿越：{raw!r}")
    norm = "/".join(parts)
    if norm != bundle_root and not norm.startswith(bundle_root + "/"):
        raise SystemExit(f"归档成员越出 {bundle_root}：{raw!r}")
    return norm

with tarfile.open(archive_path, mode="r:gz") as tf:
    members = tf.getmembers()
    if not members:
        raise SystemExit("未签名应用归档为空。")

    for m in members:
        norm_name = normalize_member_path(m.name)
        if m.isdev() or m.isfifo() or m.ischr() or m.isblk():
            raise SystemExit(f"归档包含禁止的特殊文件：{m.name!r}")
        if m.issym():
            target = m.linkname
            if "\x00" in target or target.startswith("/"):
                raise SystemExit(f"归档包含非法绝对符号链接：{m.name!r} -> {target!r}")
            parent = posixpath.dirname(norm_name)
            resolved = posixpath.normpath(posixpath.join(parent, target))
            if resolved != bundle_root and not resolved.startswith(bundle_root + "/"):
                raise SystemExit(f"归档包含越界符号链接：{m.name!r} -> {target!r}")
        elif m.islnk():
            normalize_member_path(m.linkname)
        elif not (m.isfile() or m.isdir()):
            raise SystemExit(f"归档包含不支持的成员类型：{m.name!r}")

    extract_kwargs = {"path": dest_dir, "set_attrs": True}
    if "filter" in inspect.signature(tf.extract).parameters:
        extract_kwargs["filter"] = "data"
    for m in members:
        # 归档已逐项完成白名单与越界校验，按成员安全解包。
        tf.extract(m, **extract_kwargs)
PY

app_path="$dest/${app_name}.app"
if [[ ! -d "$app_path" || -L "$app_path" ]]; then
    echo "解包后缺少应用目录：$app_path" >&2
    exit 1
fi

executable="$app_path/Contents/MacOS/${app_name}"
if [[ ! -f "$executable" || -L "$executable" ]]; then
    echo "解包后缺少合法可执行文件：$executable" >&2
    exit 1
fi

printf '%s\n' "$app_path"
