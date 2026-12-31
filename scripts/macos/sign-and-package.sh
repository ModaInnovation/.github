#!/bin/bash
set -euo pipefail

# 可信签名与 DMG 打包脚本：
# 接收已组装好的未签名 .app，在不执行调用方仓库任何脚本的前提下，
# 嵌入校验过的 Sparkle.framework、执行代码签名、校验签名并打包为 DMG。

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
moda_load_config

usage() {
    cat <<'EOF'
用法: sign-and-package.sh --unsigned-app <path/to/App.app> [选项]

选项:
  --unsigned-app <path>         已组装的未签名 .app 路径（必填）
  --sparkle-dir <path>          可选：已校验解压的 Sparkle 目录（未指定时自动调用 sparkle.sh）
  --refresh-info-plist          可选：使用当前可信 $MODA_INFO_PLIST 覆盖 .app/Contents/Info.plist
  --executable-name <name>      可选：覆盖 Contents/MacOS 可执行文件名（默认取 CFBundleExecutable）
  --dmg-name <filename>         可选：覆盖输出 DMG 文件名（默认 <AppName>-<version>-arm64.dmg）
  --volname <name>              可选：覆盖 DMG 卷名（默认 $MODA_APP_NAME）
  --sign-identity <id>          可选：覆盖代码签名身份（拒绝 ad-hoc '-'）
  --keychain <path>             可选：指定代码签名钥匙串路径
  --pin-leaf-sha1 <sha1>        可选：锚定自签名叶证书 40 位 SHA-1 指纹，自动设置 -r Designated Requirement 并执行 -R 校验
  --expected-cert-sha256 <hex>  可选：签名后提取叶证书并校验 64 位 SHA-256 指纹
  --extra-resource <path>       可选：附加复制至 Contents/Resources 的文件或 .bundle 目录（可重复传入）
  --write-sha256                可选：同步在输出目录生成 <dmg>.sha256 校验文件
  -h, --help                    显示帮助
EOF
}

unsigned_app=""
sparkle_dir=""
refresh_info_plist=false
executable_name="$MODA_EXECUTABLE_NAME"
dmg_name="${MODA_DMG_NAME:-}"
dmg_volname="$MODA_APP_NAME"
identity="$MODA_SIGN_IDENTITY"
custom_keychain="${MODA_CODESIGN_KEYCHAIN:-}"
pin_leaf_sha1="${MODA_SIGN_LEAF_SHA1:-}"
expected_cert_sha256="${MODA_EXPECTED_CERT_SHA256:-}"
write_sha256=false
extra_resources=()

while [[ $# -gt 0 ]]; do
    case "$1" in
        --unsigned-app) unsigned_app=${2:?缺少 --unsigned-app 参数}; shift 2 ;;
        --sparkle-dir) sparkle_dir=${2:?缺少 --sparkle-dir 参数}; shift 2 ;;
        --refresh-info-plist) refresh_info_plist=true; shift ;;
        --executable-name) executable_name=${2:?缺少 --executable-name 参数}; shift 2 ;;
        --dmg-name) dmg_name=${2:?缺少 --dmg-name 参数}; shift 2 ;;
        --volname) dmg_volname=${2:?缺少 --volname 参数}; shift 2 ;;
        --sign-identity) identity=${2:?缺少 --sign-identity 参数}; shift 2 ;;
        --keychain) custom_keychain=${2:?缺少 --keychain 参数}; shift 2 ;;
        --pin-leaf-sha1) pin_leaf_sha1=${2:?缺少 --pin-leaf-sha1 参数}; shift 2 ;;
        --expected-cert-sha256) expected_cert_sha256=${2:?缺少 --expected-cert-sha256 参数}; shift 2 ;;
        --extra-resource) extra_resources+=("${2:?缺少 --extra-resource 参数}"); shift 2 ;;
        --write-sha256) write_sha256=true; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "未知参数：$1" >&2; exit 1 ;;
    esac
done

if [[ -z "$unsigned_app" ]]; then
    echo "缺少 --unsigned-app 参数。" >&2
    exit 1
fi
if [[ ! -d "$unsigned_app" || -L "$unsigned_app" ]]; then
    echo "无效的未签名应用目录：$unsigned_app" >&2
    exit 1
fi
if [[ "$identity" == "-" ]]; then
    echo "正式签名打包禁止使用 ad-hoc 身份 '-'。" >&2
    exit 1
fi
if [[ -n "$pin_leaf_sha1" ]]; then
    pin_leaf_sha1=$(printf '%s' "$pin_leaf_sha1" | tr -d ':[:space:]')
    if [[ ! "$pin_leaf_sha1" =~ ^[A-Fa-f0-9]{40}$ ]]; then
        echo "无效的 --pin-leaf-sha1 指纹（应为 40 位十六进制 SHA-1）：$pin_leaf_sha1" >&2
        exit 1
    fi
    if [[ -z "$identity" ]]; then
        identity="$pin_leaf_sha1"
    fi
fi
if [[ -n "$custom_keychain" && ! -f "$custom_keychain" ]]; then
    echo "指定的代码签名钥匙串不存在：$custom_keychain" >&2
    exit 1
fi
if [[ -n "$dmg_name" ]]; then
    if [[ "$dmg_name" == *"/"* || "$dmg_name" == *".."* || "$dmg_name" != *.dmg ]]; then
        echo "无效的 --dmg-name 文件名（须为不含路径且以 .dmg 结尾的文件名）：$dmg_name" >&2
        exit 1
    fi
fi
if [[ -n "$expected_cert_sha256" ]]; then
    expected_cert_sha256=$(printf '%s' "$expected_cert_sha256" | tr -d ':[:space:]' | tr '[:lower:]' '[:upper:]')
    if [[ ! "$expected_cert_sha256" =~ ^[0-9A-F]{64}$ ]]; then
        echo "无效的 --expected-cert-sha256 指纹（应为 64 位十六进制 SHA-256）。" >&2
        exit 1
    fi
fi

src_executable="$unsigned_app/Contents/MacOS/${executable_name}"
if [[ ! -f "$src_executable" || -L "$src_executable" ]]; then
    echo "未签名应用中缺少合法可执行文件：$src_executable" >&2
    exit 1
fi
[[ "$(lipo -archs "$src_executable")" == "arm64" ]] || {
    echo "未签名应用可执行文件架构必须为 arm64：$src_executable" >&2
    exit 1
}

output_dir="$MODA_OUTPUT_DIR"
signing_dir="$MODA_SIGNING_DIR"
keychain="$signing_dir/${MODA_APP_NAME}.keychain-db"

if [[ -z "$identity" && ( ! -s "$signing_dir/identity.sha1" || ! -s "$keychain" || ! -s "$signing_dir/unlock" ) ]]; then
    echo "首次构建请先运行 ./setup-signing.sh。" >&2
    exit 1
fi

mkdir -p "$output_dir"
work=$(mktemp -d "$output_dir/.${MODA_APP_NAME}-sign.XXXXXX")
owned_sparkle=""
cleanup() {
    rm -rf -- "$work"
    if [[ -n "$owned_sparkle" ]]; then
        rm -rf -- "$owned_sparkle"
    fi
}
trap cleanup EXIT

if [[ -n "$sparkle_dir" ]]; then
    if [[ ! -d "$sparkle_dir/Sparkle.framework" || ! -f "$sparkle_dir/LICENSE" ]]; then
        echo "无效的 Sparkle 目录：$sparkle_dir" >&2
        exit 1
    fi
    sparkle="$sparkle_dir"
else
    sparkle=$(bash "$SCRIPT_DIR/sparkle.sh")
    owned_sparkle="$sparkle"
fi

for critical_rel in "Contents" "Contents/MacOS" "Contents/Resources" "Contents/Frameworks" "Contents/PlugIns" "Contents/Info.plist" "Contents/Resources/Sparkle-LICENSE.txt" "Contents/_CodeSignature"; do
    if [[ -L "$unsigned_app/$critical_rel" ]]; then
        echo "拒绝未签名应用中的关键符号链接路径：$critical_rel" >&2
        exit 1
    fi
done

app="$work/disk/${MODA_APP_NAME}.app"
mkdir -p "$work/disk"
ditto --noextattr --norsrc "$unsigned_app" "$app"

for critical_rel in "Contents" "Contents/MacOS" "Contents/Resources" "Contents/Frameworks" "Contents/PlugIns" "Contents/Info.plist" "Contents/Resources/Sparkle-LICENSE.txt" "Contents/_CodeSignature"; do
    if [[ -L "$app/$critical_rel" ]]; then
        echo "拒绝签名暂存应用中的关键符号链接路径：$critical_rel" >&2
        exit 1
    fi
done
if [[ -e "$app/Contents/PlugIns" && ! -d "$app/Contents/PlugIns" ]]; then
    echo "应用 Contents/PlugIns 必须为目录。" >&2
    exit 1
fi

if [[ "$refresh_info_plist" == true ]]; then
    rm -f -- "$app/Contents/Info.plist"
    cp -X "$MODA_INFO_PLIST" "$app/Contents/Info.plist"
fi

if [[ ${#extra_resources[@]} -gt 0 ]]; then
    mkdir -p "$app/Contents/Resources"
    for extra_res in "${extra_resources[@]}"; do
        if [[ -z "$extra_res" || -L "$extra_res" || ! -e "$extra_res" ]]; then
            echo "无效的附加资源路径（禁止符号链接或缺失）：$extra_res" >&2
            exit 1
        fi
        res_base=$(basename "$extra_res")
        if [[ -z "$res_base" || "$res_base" == "." || "$res_base" == ".." || "$res_base" == "/" || "$res_base" == *"/"* ]]; then
            echo "无效的附加资源名称：$extra_res" >&2
            exit 1
        fi
        if [[ -d "$extra_res" ]]; then
            python3 - "$extra_res" <<'PY'
import os, stat, sys
root = os.path.realpath(sys.argv[1])
for dirpath, dirnames, filenames in os.walk(root, followlinks=False):
    for name in list(dirnames) + list(filenames):
        full = os.path.join(dirpath, name)
        st = os.lstat(full)
        if stat.S_ISLNK(st.st_mode):
            target = os.readlink(full)
            if os.path.isabs(target):
                raise SystemExit(f"附加资源目录包含绝对符号链接：{full} -> {target}")
            resolved = os.path.realpath(full)
            if resolved != root and not resolved.startswith(root + os.sep):
                raise SystemExit(f"附加资源目录包含越界符号链接：{full} -> {resolved}")
PY
            rm -rf -- "$app/Contents/Resources/$res_base"
            ditto --noextattr --norsrc "$extra_res" "$app/Contents/Resources/$res_base"
        else
            rm -rf -- "$app/Contents/Resources/$res_base"
            cp -X "$extra_res" "$app/Contents/Resources/$res_base"
        fi
    done
fi

# 清理未签名产物中可能残留的旧签名、框架与许可证文件，始终从受信任的 Sparkle 归档重新嵌入（保留官方签名，不重签）。
rm -rf -- "$app/Contents/_CodeSignature" "$app/Contents/Frameworks/Sparkle.framework"
mkdir -p "$app/Contents/Frameworks" "$app/Contents/Resources"
if [[ -L "$app/Contents/Frameworks" || -L "$app/Contents/Resources" ]]; then
    echo "应用 Frameworks 或 Resources 目录异常为符号链接。" >&2
    exit 1
fi
ditto --noextattr --norsrc --arch arm64 "$sparkle/Sparkle.framework" "$app/Contents/Frameworks/Sparkle.framework"
rm -f -- "$app/Contents/Resources/Sparkle-LICENSE.txt"
cp -X "$sparkle/LICENSE" "$app/Contents/Resources/Sparkle-LICENSE.txt"
codesign --verify --strict --deep "$app/Contents/Frameworks/Sparkle.framework"

keychain_args=()
if [[ -n "$custom_keychain" ]]; then
    keychain_args=(--keychain "$custom_keychain")
fi

# Resolve signing mode once so embedded .appex bundles and the outer .app use the same path.
sign_mode=""
sign_identity=""
sign_leaf_sha1=""
if [[ -n "$pin_leaf_sha1" ]]; then
    sign_mode="pin_leaf"
    sign_identity="$identity"
    sign_leaf_sha1="$pin_leaf_sha1"
elif [[ -n "$identity" ]]; then
    sign_mode="identity"
    sign_identity="$identity"
else
    sign_mode="local_keychain"
    sign_identity=$(<"$signing_dir/identity.sha1")
    [[ "$sign_identity" =~ ^[A-Fa-f0-9]{40}$ ]]
    sign_leaf_sha1="$sign_identity"
fi

sign_bundle() {
    local target=$1
    local target_bundle_id=$2
    local entitlements_plist=${3:-}
    local ent_args=()
    if [[ -n "$entitlements_plist" ]]; then
        ent_args=(--entitlements "$entitlements_plist")
    fi
    local requirement=""
    case "$sign_mode" in
        pin_leaf)
            requirement="identifier \"${target_bundle_id}\" and certificate leaf = H\"${sign_leaf_sha1}\""
            codesign --force --timestamp=none ${keychain_args[@]+"${keychain_args[@]}"} \
                ${ent_args[@]+"${ent_args[@]}"} \
                --sign "$sign_identity" -r="designated => $requirement" "$target"
            codesign --verify --strict -R="$requirement" "$target"
            ;;
        identity)
            codesign --force --options runtime --timestamp ${keychain_args[@]+"${keychain_args[@]}"} \
                ${ent_args[@]+"${ent_args[@]}"} \
                --sign "$sign_identity" "$target"
            ;;
        local_keychain)
            requirement="identifier \"${target_bundle_id}\" and certificate leaf = H\"${sign_leaf_sha1}\""
            (
                security unlock-keychain -p "$(<"$signing_dir/unlock")" "$keychain"
                trap 'security lock-keychain "$keychain"' EXIT
                codesign --force --timestamp=none --keychain "$keychain" \
                    ${ent_args[@]+"${ent_args[@]}"} \
                    --sign "$sign_identity" -r="designated => $requirement" "$target"
            )
            codesign --verify --strict -R="$requirement" "$target"
            ;;
    esac
}

verify_leaf_cert_sha256() {
    local target=$1
    local label=$2
    local cert_extract_dir
    cert_extract_dir=$(mktemp -d "$work/cert-extract.XXXXXX")
    codesign -d --extract-certificates="$cert_extract_dir/cert-" "$target" >/dev/null 2>&1
    local leaf_cert="$cert_extract_dir/cert-0"
    if [[ ! -s "$leaf_cert" ]]; then
        echo "无法从已签名${label}提取叶证书：$target" >&2
        exit 1
    fi
    local actual_cert_sha256
    actual_cert_sha256=$(openssl x509 -inform DER -in "$leaf_cert" -noout -fingerprint -sha256 | sed 's/^.*=//' | tr -d ':[:space:]' | tr '[:lower:]' '[:upper:]')
    if [[ "$actual_cert_sha256" != "$expected_cert_sha256" ]]; then
        echo "已签名${label}叶证书 SHA-256（${actual_cert_sha256}）与预期（${expected_cert_sha256}）不匹配。" >&2
        exit 1
    fi
}

# Stamp host versions into embedded .appex extensions and re-sign them with minimal sandbox entitlements
# before signing the outer .app bundle. Untrusted entitlements from build artifacts are never reused.
if [[ -d "$app/Contents/PlugIns" ]]; then
    shopt -s nullglob
    appex_bundles=("$app/Contents/PlugIns"/*.[aA][pP][pP][eE][xX])
    shopt -u nullglob
    if [[ ${#appex_bundles[@]} -gt 0 ]]; then
        host_short_version=$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")
        host_bundle_version=$(plutil -extract CFBundleVersion raw "$app/Contents/Info.plist")
        if [[ -z "$host_short_version" || -z "$host_bundle_version" ]]; then
            echo "宿主应用 Info.plist 缺少有效的 CFBundleShortVersionString 或 CFBundleVersion。" >&2
            exit 1
        fi
        appex_entitlements="$work/appex-entitlements.plist"
        cat > "$appex_entitlements" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>com.apple.security.app-sandbox</key>
	<true/>
</dict>
</plist>
EOF
        for appex in "${appex_bundles[@]}"; do
            if [[ -L "$appex" || ! -d "$appex" ]]; then
                echo "拒绝无效或符号链接扩展包：$appex" >&2
                exit 1
            fi
            if [[ -L "$appex/Contents" || ! -d "$appex/Contents" ]]; then
                echo "拒绝缺失或符号链接扩展包 Contents 目录：$appex" >&2
                exit 1
            fi
            if [[ -L "$appex/Contents/MacOS" || ! -d "$appex/Contents/MacOS" ]]; then
                echo "拒绝缺失或符号链接扩展包 Contents/MacOS 目录：$appex" >&2
                exit 1
            fi
            if [[ -L "$appex/Contents/Info.plist" || ! -f "$appex/Contents/Info.plist" ]]; then
                echo "拒绝缺失或符号链接扩展包 Info.plist：$appex" >&2
                exit 1
            fi
            if [[ -L "$appex/Contents/_CodeSignature" ]]; then
                echo "拒绝符号链接扩展包 _CodeSignature：$appex" >&2
                exit 1
            fi

            appex_meta=$(python3 - "$appex" "$MODA_BUNDLE_ID" <<'PY'
import os
import plistlib
import re
import stat
import sys

appex_path, host_bundle_id = sys.argv[1:3]
real_appex = os.path.realpath(appex_path)

for dirpath, dirnames, filenames in os.walk(real_appex, followlinks=False):
    for name in list(dirnames) + list(filenames):
        full = os.path.join(dirpath, name)
        st = os.lstat(full)
        if stat.S_ISLNK(st.st_mode):
            target = os.readlink(full)
            if os.path.isabs(target):
                raise SystemExit(f"扩展包包含绝对符号链接：{full} -> {target}")
            resolved = os.path.realpath(full)
            if resolved != real_appex and not resolved.startswith(real_appex + os.sep):
                raise SystemExit(f"扩展包包含越界符号链接：{full} -> {resolved}")

macos_dir = os.path.join(appex_path, "Contents", "MacOS")
for entry in sorted(os.listdir(macos_dir)):
    if os.path.islink(os.path.join(macos_dir, entry)):
        raise SystemExit(f"扩展包 Contents/MacOS 包含非法符号链接：{entry}")

plist_path = os.path.join(appex_path, "Contents", "Info.plist")
try:
    with open(plist_path, "rb") as fh:
        data = plistlib.load(fh)
except Exception as exc:
    raise SystemExit(f"无法解析扩展包 Info.plist：{exc}")
if not isinstance(data, dict):
    raise SystemExit("扩展包 Info.plist 根节点必须为 dict。")

appex_id = data.get("CFBundleIdentifier")
if (
    not isinstance(appex_id, str)
    or not appex_id.startswith(host_bundle_id + ".")
    or ".." in appex_id
    or not re.fullmatch(r"[A-Za-z0-9.-]+", appex_id)
    or not re.fullmatch(
        r"[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+",
        appex_id,
    )
):
    raise SystemExit(f"扩展包 CFBundleIdentifier 无效（必须以 {host_bundle_id}. 开头且为合法反向域名）：{appex_id!r}")

pkg_type = data.get("CFBundlePackageType")
if pkg_type != "XPC!":
    raise SystemExit(f"扩展包 CFBundlePackageType 必须为 'XPC!'（实际：{pkg_type!r}）。")

ns_ext = data.get("NSExtension")
ext_point = ns_ext.get("NSExtensionPointIdentifier") if isinstance(ns_ext, dict) else None
allowed_points = {
    "com.apple.quicklook.preview",
    "com.apple.quicklook.thumbnail",
}
if ext_point not in allowed_points:
    raise SystemExit(f"扩展包 NSExtensionPointIdentifier 不在允许列表中：{ext_point!r}")

appex_exec = data.get("CFBundleExecutable")
if (
    not isinstance(appex_exec, str)
    or not appex_exec
    or "/" in appex_exec
    or "\\" in appex_exec
    or "\x00" in appex_exec
    or appex_exec in (".", "..")
    or ".." in appex_exec
    or not re.fullmatch(r"[A-Za-z0-9]([A-Za-z0-9._-]| [A-Za-z0-9._-])*", appex_exec)
):
    raise SystemExit(f"扩展包 CFBundleExecutable 无效：{appex_exec!r}")

print(appex_id)
print(appex_exec)
PY
            )
            appex_id=""
            appex_exec=""
            {
                IFS= read -r appex_id
                IFS= read -r appex_exec
            } <<< "$appex_meta"
            if [[ -z "$appex_id" || -z "$appex_exec" ]]; then
                echo "无法读取扩展包标识或可执行文件名：$appex" >&2
                exit 1
            fi

            appex_exec_path="$appex/Contents/MacOS/$appex_exec"
            if [[ -L "$appex_exec_path" || ! -f "$appex_exec_path" ]]; then
                echo "扩展包缺少合法可执行文件：$appex_exec_path" >&2
                exit 1
            fi
            appex_archs=$(lipo -archs "$appex_exec_path" 2>/dev/null || true)
            if [[ "$appex_archs" != "arm64" ]]; then
                echo "扩展包可执行文件架构必须为 arm64（实际：${appex_archs:-unknown}）：$appex_exec_path" >&2
                exit 1
            fi

            plutil -replace CFBundleShortVersionString -string "$host_short_version" "$appex/Contents/Info.plist"
            plutil -replace CFBundleVersion -string "$host_bundle_version" "$appex/Contents/Info.plist"
            plutil -lint -s "$appex/Contents/Info.plist"

            rm -rf -- "$appex/Contents/_CodeSignature"
            sign_bundle "$appex" "$appex_id" "$appex_entitlements"
            codesign --verify --strict --deep "$appex"
            if [[ -n "$expected_cert_sha256" ]]; then
                verify_leaf_cert_sha256 "$appex" "扩展"
            fi

            appex_actual_entitlements="$work/appex-actual-entitlements.plist"
            rm -f -- "$appex_actual_entitlements"
            codesign -d --entitlements - --xml "$appex" > "$appex_actual_entitlements" 2>/dev/null
            python3 - "$appex_actual_entitlements" <<'PY'
import plistlib
import sys

with open(sys.argv[1], "rb") as fh:
    raw = fh.read()
if not raw.strip():
    raise SystemExit("已签名扩展包缺少 entitlements。")
data = plistlib.loads(raw)
if not isinstance(data, dict) or len(data) != 1 or data.get("com.apple.security.app-sandbox") is not True:
    raise SystemExit(f"已签名扩展包 entitlements 必须仅包含 com.apple.security.app-sandbox = true（实际：{data!r}）。")
PY
            rm -f -- "$appex_actual_entitlements"
        done
    fi
fi

sign_bundle "$app" "$MODA_BUNDLE_ID"
codesign --verify --strict --deep "$app"
codesign --verify --strict --deep "$app/Contents/Frameworks/Sparkle.framework"

if [[ -n "$expected_cert_sha256" ]]; then
    verify_leaf_cert_sha256 "$app" "应用"
fi

ln -s /Applications "$work/disk/Applications"
version=$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")
name="${dmg_name:-${MODA_APP_NAME}-${version}-arm64.dmg}"
hdiutil create -quiet -volname "$dmg_volname" -srcfolder "$work/disk" -format UDZO -fs HFS+ "$work/$name"
hdiutil verify -quiet "$work/$name"

if [[ -e "$output_dir/${MODA_APP_NAME}.app" ]]; then
    mv "$output_dir/${MODA_APP_NAME}.app" "$work/previous.app"
fi
if ! mv "$app" "$output_dir/${MODA_APP_NAME}.app"; then
    if [[ -d "$work/previous.app" ]]; then
        mv "$work/previous.app" "$output_dir/${MODA_APP_NAME}.app"
    fi
    exit 1
fi
mv "$work/$name" "$output_dir/$name"
if [[ "$write_sha256" == true ]]; then
    (cd "$output_dir" && shasum -a 256 "$name" > "${name}.sha256")
fi
echo "$output_dir/${MODA_APP_NAME}.app"
echo "$output_dir/$name"
