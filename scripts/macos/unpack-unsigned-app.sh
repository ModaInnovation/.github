#!/bin/bash
set -euo pipefail
umask 077

# 校验构建 Job 产出的未签名应用归档 SHA-256 并安全解包：
# - 严禁硬链接、绝对路径、.. 路径穿越、特殊设备文件及符号链接穿越/链式逃逸；
# - 不依赖 tarfile.extract(filter=...) 降级，在系统 Python 3.9 与新版 Python 行为完全一致；
# - 解包后递归校验关键 bundle 路径均非符号链接且所有符号链接最终落点严格在 .app 目录内。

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
app_path="${dest%/}/${app_name}.app"
rm -rf -- "$app_path"

if ! python3 - "$archive" "$dest" "${app_name}.app" "$app_name" <<'PY'
import os
import plistlib
import posixpath
import shutil
import stat
import sys
import tarfile

archive_path, dest_dir, bundle_root, app_name = sys.argv[1:5]

protected_non_symlinks = {
    bundle_root.lower(),
    f"{bundle_root}/Contents".lower(),
    f"{bundle_root}/Contents/MacOS".lower(),
    f"{bundle_root}/Contents/MacOS/{app_name}".lower(),
    f"{bundle_root}/Contents/Resources".lower(),
    f"{bundle_root}/Contents/Frameworks".lower(),
    f"{bundle_root}/Contents/PlugIns".lower(),
    f"{bundle_root}/Contents/Info.plist".lower(),
    f"{bundle_root}/Contents/Resources/Sparkle-LICENSE.txt".lower(),
    f"{bundle_root}/Contents/_CodeSignature".lower(),
}

plugins_prefix = f"{bundle_root}/Contents/PlugIns/".lower()

def is_protected_non_symlink(lower_name: str) -> bool:
    if lower_name in protected_non_symlinks:
        return True
    if not lower_name.startswith(plugins_prefix):
        return False
    rel = lower_name[len(plugins_prefix):]
    parts = rel.split("/")
    if not parts or not parts[0].endswith(".appex"):
        return False
    if len(parts) == 1:
        return True
    if len(parts) == 2 and parts[1] == "contents":
        return True
    if len(parts) == 3 and parts[1] == "contents" and parts[2] in ("macos", "info.plist", "_codesignature"):
        return True
    if len(parts) >= 4 and parts[1] == "contents" and parts[2] == "macos":
        return True
    return False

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

def ancestors_of(norm_path: str):
    parts = norm_path.split("/")
    for i in range(1, len(parts)):
        yield "/".join(parts[:i])

def ensure_safe_parent_dir(dest_root: str, rel_dir: str):
    cur = dest_root
    if not rel_dir:
        return
    for seg in rel_dir.split("/"):
        cur = os.path.join(cur, seg)
        if os.path.islink(cur):
            raise SystemExit(f"解包父目录存在符号链接：{cur}")
        if os.path.exists(cur):
            if not os.path.isdir(cur):
                raise SystemExit(f"解包父目录路径非目录：{cur}")
        else:
            os.mkdir(cur, 0o755)

with tarfile.open(archive_path, mode="r:gz") as tf:
    members = tf.getmembers()
    if not members:
        raise SystemExit("未签名应用归档为空。")

    # Pass 1: 收集所有成员与符号链接，禁止硬链接、设备文件与关键路径符号链接。
    normalized_entries = []
    all_symlinks = set()
    seen_paths = set()
    for m in members:
        norm_name = normalize_member_path(m.name)
        lower_name = norm_name.lower()
        if m.islnk():
            raise SystemExit(f"归档禁止包含硬链接：{m.name!r} -> {m.linkname!r}")
        if m.isdev() or m.isfifo() or m.ischr() or m.isblk():
            raise SystemExit(f"归档包含禁止的特殊文件：{m.name!r}")
        if not (m.isfile() or m.isdir() or m.issym()):
            raise SystemExit(f"归档包含不支持的成员类型：{m.name!r}")
        if m.issym():
            if is_protected_non_symlink(lower_name):
                raise SystemExit(f"关键 bundle 路径禁止为符号链接：{norm_name!r}")
            target = m.linkname
            if "\x00" in target or "\\" in target or target.startswith("/") or target == "":
                raise SystemExit(f"归档包含非法符号链接目标：{m.name!r} -> {target!r}")
            resolved = posixpath.normpath(posixpath.join(posixpath.dirname(norm_name), target))
            if resolved != bundle_root and not resolved.startswith(bundle_root + "/"):
                raise SystemExit(f"归档包含越界符号链接：{m.name!r} -> {target!r}")
            all_symlinks.add(lower_name)
        if lower_name in seen_paths and not m.isdir():
            raise SystemExit(f"归档包含重复成员路径：{norm_name!r}")
        seen_paths.add(lower_name)
        normalized_entries.append((m, norm_name))

    # Pass 2: 拒绝任何成员（含符号链接目标）的任意祖先目录经过已见符号链接（阻断链式逃逸）。
    for m, norm_name in normalized_entries:
        for anc in ancestors_of(norm_name):
            if anc.lower() in all_symlinks:
                raise SystemExit(f"归档成员路径经过符号链接（疑似链式逃逸）：{norm_name!r} 经过 {anc!r}")
        if m.issym():
            resolved = posixpath.normpath(posixpath.join(posixpath.dirname(norm_name), m.linkname))
            if resolved.lower() in all_symlinks:
                raise SystemExit(f"归档禁止符号链接指向另一符号链接：{norm_name!r} -> {m.linkname!r}")
            for anc in ancestors_of(resolved):
                if anc.lower() in all_symlinks:
                    raise SystemExit(f"归档符号链接目标经过另一符号链接：{norm_name!r} -> {m.linkname!r}")

    # Pass 3: 使用 O_NOFOLLOW/O_EXCL 手动安全解包，绝不降级到无过滤 tarfile.extract()。
    real_dest = os.path.realpath(dest_dir)
    for m, norm_name in normalized_entries:
        rel_parent = posixpath.dirname(norm_name)
        ensure_safe_parent_dir(real_dest, rel_parent)
        dst_path = os.path.join(real_dest, *norm_name.split("/"))
        mode = (m.mode & 0o777) if m.mode else (0o755 if m.isdir() else 0o644)

        if m.isdir():
            if os.path.islink(dst_path):
                raise SystemExit(f"目录目标意外为符号链接：{dst_path}")
            if not os.path.exists(dst_path):
                os.mkdir(dst_path, mode | 0o700)
        elif m.issym():
            if os.path.lexists(dst_path):
                raise SystemExit(f"符号链接目标已存在：{dst_path}")
            os.symlink(m.linkname, dst_path)
        elif m.isfile():
            src_fh = tf.extractfile(m)
            if src_fh is None:
                raise SystemExit(f"无法读取常规文件成员：{norm_name!r}")
            flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL
            if hasattr(os, "O_NOFOLLOW"):
                flags |= os.O_NOFOLLOW
            fd = os.open(dst_path, flags, mode)
            try:
                with os.fdopen(fd, "wb") as out_fh:
                    shutil.copyfileobj(src_fh, out_fh)
            finally:
                src_fh.close()
            os.chmod(dst_path, mode)

# Pass 4: 解包后递归强断言关键路径均非符号链接，且 bundle 内所有符号链接真实落点严格在 app_path 内。
app_abs = os.path.join(os.path.realpath(dest_dir), bundle_root)
if os.path.islink(app_abs) or not os.path.isdir(app_abs):
    raise SystemExit(f"解包后应用根目录无效：{app_abs}")
real_app = os.path.realpath(app_abs)

for req_dir in ("Contents", os.path.join("Contents", "MacOS"), os.path.join("Contents", "Resources")):
    p = os.path.join(app_abs, req_dir)
    if os.path.islink(p) or not os.path.isdir(p):
        raise SystemExit(f"关键目录缺失或为符号链接：{req_dir}")

for opt_path in (
    os.path.join("Contents", "Frameworks"),
    os.path.join("Contents", "PlugIns"),
    os.path.join("Contents", "Info.plist"),
    os.path.join("Contents", "Resources", "Sparkle-LICENSE.txt"),
    os.path.join("Contents", "_CodeSignature"),
):
    p = os.path.join(app_abs, opt_path)
    if os.path.islink(p):
        raise SystemExit(f"关键 bundle 路径禁止为符号链接：{opt_path}")

plugins_dir = os.path.join(app_abs, "Contents", "PlugIns")
if os.path.lexists(plugins_dir):
    if os.path.islink(plugins_dir) or not os.path.isdir(plugins_dir):
        raise SystemExit("关键目录 Contents/PlugIns 无效或为符号链接。")
    for entry in sorted(os.listdir(plugins_dir)):
        if not entry.lower().endswith(".appex"):
            continue
        appex_abs = os.path.join(plugins_dir, entry)
        if os.path.islink(appex_abs) or not os.path.isdir(appex_abs):
            raise SystemExit(f"扩展包目录无效或为符号链接：Contents/PlugIns/{entry}")
        for req_sub in ("Contents", os.path.join("Contents", "MacOS")):
            sub_p = os.path.join(appex_abs, req_sub)
            if os.path.islink(sub_p) or not os.path.isdir(sub_p):
                raise SystemExit(f"扩展包关键目录缺失或为符号链接：Contents/PlugIns/{entry}/{req_sub}")
        appex_plist = os.path.join(appex_abs, "Contents", "Info.plist")
        if os.path.islink(appex_plist) or not os.path.isfile(appex_plist):
            raise SystemExit(f"扩展包 Info.plist 缺失或为符号链接：Contents/PlugIns/{entry}/Contents/Info.plist")
        appex_codesig = os.path.join(appex_abs, "Contents", "_CodeSignature")
        if os.path.islink(appex_codesig):
            raise SystemExit(f"扩展包 _CodeSignature 禁止为符号链接：Contents/PlugIns/{entry}/Contents/_CodeSignature")
        appex_macos = os.path.join(appex_abs, "Contents", "MacOS")
        for item in sorted(os.listdir(appex_macos)):
            if os.path.islink(os.path.join(appex_macos, item)):
                raise SystemExit(f"扩展包可执行目录禁止符号链接：Contents/PlugIns/{entry}/Contents/MacOS/{item}")
        try:
            with open(appex_plist, "rb") as fh:
                plist_data = plistlib.load(fh)
        except Exception as exc:
            raise SystemExit(f"无法解析扩展包 Info.plist（Contents/PlugIns/{entry}）：{exc}")
        if not isinstance(plist_data, dict):
            raise SystemExit(f"扩展包 Info.plist 根节点必须为 dict：Contents/PlugIns/{entry}")
        appex_exe_name = plist_data.get("CFBundleExecutable")
        if (
            not isinstance(appex_exe_name, str)
            or not appex_exe_name
            or "/" in appex_exe_name
            or "\\" in appex_exe_name
            or "\x00" in appex_exe_name
            or appex_exe_name in (".", "..")
            or ".." in appex_exe_name
        ):
            raise SystemExit(f"扩展包 CFBundleExecutable 无效：Contents/PlugIns/{entry}")
        appex_exe = os.path.join(appex_macos, appex_exe_name)
        if os.path.islink(appex_exe) or not os.path.isfile(appex_exe):
            raise SystemExit(f"扩展包缺少合法可执行文件：Contents/PlugIns/{entry}/Contents/MacOS/{appex_exe_name}")

exe_path = os.path.join(app_abs, "Contents", "MacOS", app_name)
if os.path.islink(exe_path) or not os.path.isfile(exe_path):
    raise SystemExit(f"解包后缺少合法可执行文件：{exe_path}")

for dirpath, dirnames, filenames in os.walk(app_abs, followlinks=False):
    for name in list(dirnames) + list(filenames):
        full = os.path.join(dirpath, name)
        st = os.lstat(full)
        if stat.S_ISLNK(st.st_mode):
            link_target = os.readlink(full)
            if os.path.isabs(link_target):
                raise SystemExit(f"解包后发现绝对符号链接：{full} -> {link_target}")
            resolved = os.path.realpath(full)
            if resolved != real_app and not resolved.startswith(real_app + os.sep):
                raise SystemExit(f"解包后符号链接越出应用根目录：{full} -> {resolved}")
        elif not (stat.S_ISREG(st.st_mode) or stat.S_ISDIR(st.st_mode)):
            raise SystemExit(f"解包后发现非常规文件/目录：{full}")
PY
then
    rm -rf -- "$app_path"
    exit 1
fi

printf '%s\n' "$app_path"
