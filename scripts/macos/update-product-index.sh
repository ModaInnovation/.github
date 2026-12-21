#!/bin/bash
set -euo pipefail
umask 077

# 读取并验签 R2 上的 Moda Hub 产品索引（默认 hub/product-index.json），
# 合并新产品/版本元数据并严格递增 sequence，Ed25519 重签后通过 If-Match/If-None-Match 写回并回读验签。

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SWIFT_TOOL_SRC="${SCRIPT_DIR}/product-index-tool.swift"
INDEX_CACHE_CONTROL="public, max-age=60, stale-while-revalidate=300"

usage() {
    cat <<'EOF'
用法: update-product-index.sh (--product-id <id> [产品选项] | --batch-file <json>) [R2 与签名选项]
R2/签名: --bucket --r2-key --public-base-url --fallback-index-url --api-base-url --key-id
         --signing-key-file --max-retries --retry-delay --input-index --output --generated-at --dry-run
产品项:  --product-id --bundle-id --display-name --summary --website-url --icon-url --release-channel
         --slug --tag --version --build --minimum-macos --architecture --dmg --app --info-plist
         --latest-json --artifact-url --sha256 --size-in-bytes --published-at --release-notes --signature-status
批量项:  --batch-file <path>（JSON 数组，单次原子合并并递增一次 sequence）
EOF
}

die() { echo "错误：$*" >&2; exit 1; }
file_size_bytes() { stat -f %z "$1" 2>/dev/null || stat -c %s "$1"; }
compute_sha256() {
    if command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1" | awk '{print tolower($1)}'
    elif command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | awk '{print tolower($1)}'
    else die "缺少 shasum 或 sha256sum。"; fi
}
encode_object_key() { jq -rn --arg key "$1" '$key | split("/") | map(@uri) | join("/")'; }
plist_value() { plutil -extract "$1" raw "$2" 2>/dev/null || true; }

validate_http_url() {
    local url=$1 allow_loopback=$2 label=$3
    [[ "$url" =~ ^https://[^[:space:]]+$ ]] && return 0
    [[ "$allow_loopback" == true && "$url" =~ ^http://(127\.0\.0\.1|localhost)(:[0-9]+)?(/[^[:space:]]*)?$ ]] && return 0
    die "无效的 ${label}：$url"
}

detect_app_arch() {
    local exec_name exec_path archs
    exec_name=$(plist_value CFBundleExecutable "$2")
    exec_path="$1/Contents/MacOS/$exec_name"
    [[ -n "$exec_name" && -f "$exec_path" ]] || return 0
    archs=$(lipo -archs "$exec_path" 2>/dev/null || true)
    if [[ "$archs" == *arm64* && "$archs" == *x86_64* ]]; then printf 'universal'
    elif [[ "$archs" == *arm64* ]]; then printf 'arm64'
    elif [[ "$archs" == *x86_64* ]]; then printf 'x86_64'; fi
}

detect_app_signature_status() {
    local display
    command -v codesign >/dev/null 2>&1 || { printf 'unknown'; return 0; }
    if ! codesign --verify --deep --strict "$1" >/dev/null 2>&1; then
        display=$(codesign -dvv "$1" 2>&1 || true)
        grep -qi 'not signed at all' <<< "$display" && printf 'unsigned' || printf 'invalid'
        return 0
    fi
    display=$(codesign -dvv "$1" 2>&1 || true)
    if grep -qi '^Authority=.*Developer ID' <<< "$display"; then printf 'developerID'
    elif grep -Eqi '^Authority=.*(Apple Distribution|3rd Party Mac Developer)' <<< "$display"; then printf 'appStore'
    else printf 'selfSigned'; fi
}

bucket="${R2_BUCKET:-moda-releases}"
r2_key="${PRODUCT_INDEX_R2_KEY:-hub/product-index.json}"
public_base_url="${R2_PUBLIC_BASE_URL:-https://dl.modainnovation.com}"
fallback_index_url="${PRODUCT_INDEX_FALLBACK_URL:-https://modainnovation.com/.well-known/moda/product-index.json}"
api_base_url="${CLOUDFLARE_API_BASE_URL:-https://api.cloudflare.com/client/v4}"
key_id="${PRODUCT_INDEX_KEY_ID:-moda-hub-v1}"
signing_key_file=""; max_retries=5; retry_delay=1; input_index=""; output_path=""; generated_at=""; dry_run=false
batch_file=""; product_id=""; bundle_id=""; display_name=""; summary=""; website_url=""; icon_url=""; release_channel=""
slug="${R2_APP_SLUG:-}"; tag="${RELEASE_TAG:-}"; version=""; build=""; minimum_macos=""; architecture=""
dmg_path=""; app_path=""; info_plist=""; latest_json=""; artifact_url=""; sha256=""; size_in_bytes=""; published_at=""; release_notes=""; signature_status=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --bucket) bucket=${2:?}; shift 2 ;; --r2-key) r2_key=${2:?}; shift 2 ;;
        --public-base-url) public_base_url=${2:?}; shift 2 ;; --fallback-index-url) fallback_index_url=${2:?}; shift 2 ;;
        --api-base-url) api_base_url=${2:?}; shift 2 ;; --key-id) key_id=${2:?}; shift 2 ;;
        --signing-key-file) signing_key_file=${2:?}; shift 2 ;; --max-retries) max_retries=${2:?}; shift 2 ;;
        --retry-delay) retry_delay=${2:?}; shift 2 ;; --input-index) input_index=${2:?}; shift 2 ;;
        --output) output_path=${2:?}; shift 2 ;; --generated-at) generated_at=${2:?}; shift 2 ;;
        --dry-run) dry_run=true; shift ;; --batch-file) batch_file=${2:?}; shift 2 ;;
        --product-id) product_id=${2:?}; shift 2 ;; --bundle-id) bundle_id=${2:?}; shift 2 ;;
        --display-name) display_name=${2:?}; shift 2 ;; --summary) summary=${2:?}; shift 2 ;;
        --website-url) website_url=${2:?}; shift 2 ;; --icon-url) icon_url=${2:?}; shift 2 ;;
        --release-channel) release_channel=${2:?}; shift 2 ;; --slug) slug=${2:?}; shift 2 ;;
        --tag) tag=${2:?}; shift 2 ;; --version) version=${2:?}; shift 2 ;;
        --build) build=${2:?}; shift 2 ;; --minimum-macos) minimum_macos=${2:?}; shift 2 ;;
        --architecture) architecture=${2:?}; shift 2 ;; --dmg) dmg_path=${2:?}; shift 2 ;;
        --app) app_path=${2:?}; shift 2 ;; --info-plist) info_plist=${2:?}; shift 2 ;;
        --latest-json) latest_json=${2:?}; shift 2 ;; --artifact-url) artifact_url=${2:?}; shift 2 ;;
        --sha256) sha256=${2:?}; shift 2 ;; --size-in-bytes) size_in_bytes=${2:?}; shift 2 ;;
        --published-at) published_at=${2:?}; shift 2 ;; --release-notes) release_notes=${2:?}; shift 2 ;;
        --signature-status) signature_status=${2:?}; shift 2 ;;
        -h|--help) usage; exit 0 ;; *) die "未知参数：$1" ;;
    esac
done

command -v jq >/dev/null 2>&1 || die "缺少 jq。"
command -v swiftc >/dev/null 2>&1 || die "缺少 swiftc。"
[[ -f "$SWIFT_TOOL_SRC" ]] || die "未找到辅助工具源码：$SWIFT_TOOL_SRC"

public_base_url="${public_base_url%/}"; api_base_url="${api_base_url%/}"; r2_key="${r2_key#/}"
validate_http_url "$public_base_url" false "公网基址（必须以 https:// 开头）"
validate_http_url "$api_base_url" true "API 基址（仅允许 https:// 或本地回环）"
validate_http_url "$fallback_index_url" true "fallback 索引地址"
[[ "$bucket" =~ ^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]$ ]] || die "无效的 R2 桶名：$bucket"
[[ -n "$r2_key" && "$r2_key" != *".."* && ! "$r2_key" =~ [[:space:]] ]] || die "无效的 R2 对象键：$r2_key"
[[ "$max_retries" =~ ^[1-9][0-9]*$ ]] || die "--max-retries 必须为正整数：$max_retries"
[[ "$retry_delay" =~ ^[0-9]+(\.[0-9]+)?$ ]] || die "--retry-delay 必须为非负数字：$retry_delay"

if [[ -n "$signing_key_file" ]]; then [[ -f "$signing_key_file" ]] || die "未找到签名私钥文件：$signing_key_file"
elif [[ -z "${MODA_PRODUCT_INDEX_SIGNING_KEY:-}" ]]; then die "缺少签名私钥（MODA_PRODUCT_INDEX_SIGNING_KEY 或 --signing-key-file）。"; fi

if [[ -n "$input_index" ]]; then
    [[ -f "$input_index" ]] || die "未找到离线基线索引文件：$input_index"
    [[ "$dry_run" == true ]] || die "--input-index 仅支持配合 --dry-run 使用。"
fi

need_r2_auth=false
[[ "$dry_run" == false || -z "$input_index" ]] && need_r2_auth=true
account_id="${CLOUDFLARE_ACCOUNT_ID:-}"
api_token="${CLOUDFLARE_R2_API_TOKEN:-${CLOUDFLARE_API_TOKEN:-}}"
if [[ "$dry_run" == false ]]; then
    [[ "$account_id" =~ ^[0-9a-fA-F]{32}$ ]] || die "CLOUDFLARE_ACCOUNT_ID 缺失或格式无效（应为 32 位十六进制）。"
    [[ -n "$api_token" && "$api_token" != *$'\r'* && "$api_token" != *$'\n'* ]] || die "CLOUDFLARE_R2_API_TOKEN 缺失或包含非法换行符。"
    command -v curl >/dev/null 2>&1 || die "缺少 curl。"
elif [[ -z "$input_index" ]]; then
    command -v curl >/dev/null 2>&1 || die "缺少 curl。"
    if [[ -n "$account_id" || -n "$api_token" ]]; then
        [[ "$account_id" =~ ^[0-9a-fA-F]{32}$ ]] || die "CLOUDFLARE_ACCOUNT_ID 格式无效。"
        [[ -n "$api_token" && "$api_token" != *$'\r'* && "$api_token" != *$'\n'* ]] || die "CLOUDFLARE_R2_API_TOKEN 无效。"
    else need_r2_auth=false; fi
fi

tmp_dir=$(mktemp -d)
trap 'rm -rf -- "$tmp_dir"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

tool_bin="$tmp_dir/product-index-tool"
swiftc -parse-as-library "$SWIFT_TOOL_SRC" -o "$tool_bin"

updates_json="$tmp_dir/updates.json"
if [[ -n "$batch_file" ]]; then
    [[ -f "$batch_file" ]] || die "未找到批量更新文件：$batch_file"
    jq -e 'type == "array" and length > 0' "$batch_file" >/dev/null || die "--batch-file 必须为非空 JSON 数组。"
    cp "$batch_file" "$updates_json"
else
    [[ -n "$product_id" ]] || die "缺少 --product-id（或使用 --batch-file）。"
    latest_asset=""
    if [[ -n "$latest_json" ]]; then
        [[ -f "$latest_json" ]] || die "未找到 latest.json：$latest_json"
        [[ -n "$slug" ]] || slug=$(jq -r '.app // empty' "$latest_json")
        [[ -n "$tag" ]] || tag=$(jq -r '.tag // empty' "$latest_json")
        [[ -n "$version" ]] || version=$(jq -r '.version // empty' "$latest_json")
        [[ -n "$artifact_url" ]] || artifact_url=$(jq -r '.url // empty' "$latest_json")
        [[ -n "$sha256" ]] || sha256=$(jq -r '.sha256 // empty' "$latest_json")
        [[ -n "$size_in_bytes" ]] || size_in_bytes=$(jq -r '.size // empty' "$latest_json")
        [[ -n "$published_at" ]] || published_at=$(jq -r '.publishedAt // empty' "$latest_json")
        latest_asset=$(jq -r '.asset // empty' "$latest_json")
    fi
    if [[ -n "$app_path" ]]; then
        [[ -d "$app_path" ]] || die "未找到应用包：$app_path"
        [[ -n "$info_plist" ]] || info_plist="$app_path/Contents/Info.plist"
    fi
    if [[ -n "$info_plist" ]]; then
        [[ -f "$info_plist" ]] || die "未找到 Info.plist：$info_plist"
        [[ -n "$bundle_id" ]] || bundle_id=$(plist_value CFBundleIdentifier "$info_plist")
        [[ -n "$display_name" ]] || display_name=$(plist_value CFBundleDisplayName "$info_plist")
        [[ -n "$display_name" ]] || display_name=$(plist_value CFBundleName "$info_plist")
        [[ -n "$version" ]] || version=$(plist_value CFBundleShortVersionString "$info_plist")
        [[ -n "$build" ]] || build=$(plist_value CFBundleVersion "$info_plist")
        [[ -n "$minimum_macos" ]] || minimum_macos=$(plist_value LSMinimumSystemVersion "$info_plist")
    fi
    if [[ -n "$app_path" ]]; then
        [[ -n "$architecture" ]] || architecture=$(detect_app_arch "$app_path" "$info_plist")
        if [[ -z "$signature_status" ]]; then
            signature_status=$(detect_app_signature_status "$app_path")
            case "$signature_status" in
                unsigned|invalid|unknown) die "应用包签名状态不可发布（${signature_status}）：$app_path" ;;
            esac
        fi
    fi
    dmg_filename="$latest_asset"
    if [[ -n "$dmg_path" ]]; then
        [[ -f "$dmg_path" ]] || die "未找到 DMG 文件：$dmg_path"
        dmg_filename=$(basename "$dmg_path")
        actual_sha=$(compute_sha256 "$dmg_path")
        actual_size=$(file_size_bytes "$dmg_path")
        sha_lower=$(printf '%s' "$sha256" | tr '[:upper:]' '[:lower:]')
        [[ -z "$sha_lower" || "$sha_lower" == "$actual_sha" ]] || die "sha256 与 DMG 实际值不一致。"
        [[ -z "$size_in_bytes" || "$size_in_bytes" == "$actual_size" ]] || die "sizeInBytes 与 DMG 实际值不一致。"
        sha256="$actual_sha"; size_in_bytes="$actual_size"
        if [[ -z "$architecture" ]]; then
            case "$dmg_filename" in *-universal.dmg) architecture="universal" ;; *-x86_64.dmg) architecture="x86_64" ;; *-arm64.dmg) architecture="arm64" ;; esac
        fi
    fi
    [[ -n "$version" || -z "$tag" ]] || version="${tag#v}"
    [[ -n "$tag" || -z "$version" ]] || tag="v${version}"
    if [[ -z "$slug" ]]; then
        repo_source="${GITHUB_REPOSITORY:-${GH_REPO:-}}"
        [[ -n "$repo_source" ]] && slug="${repo_source#*/}" || slug="${MODA_APP_SLUG:-}"
    fi
    [[ -n "$slug" ]] && slug=$(printf '%s' "$slug" | tr '[:upper:]' '[:lower:]')
    if [[ -z "$artifact_url" && -n "$slug" && -n "$tag" && -n "$dmg_filename" ]]; then
        artifact_url="${public_base_url}/$(encode_object_key "${slug}/${tag}/${dmg_filename}")"
    fi
    [[ -n "$architecture" ]] || architecture="arm64"
    [[ -n "$signature_status" ]] || signature_status="selfSigned"
    [[ -n "$published_at" ]] || published_at=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
    [[ -z "$size_in_bytes" || "$size_in_bytes" =~ ^[1-9][0-9]*$ ]] || die "sizeInBytes 必须为正整数：$size_in_bytes"

    jq -n \
        --arg productId "$product_id" --arg bundleId "$bundle_id" --arg displayName "$display_name" \
        --arg summary "$summary" --arg websiteURL "$website_url" --arg iconURL "$icon_url" \
        --arg releaseChannel "$release_channel" --arg minimumMacOS "$minimum_macos" \
        --arg architecture "$architecture" --arg version "$version" --arg build "$build" \
        --arg publishedAt "$published_at" --arg releaseNotes "$release_notes" \
        --arg artifactUrl "$artifact_url" --arg sha256 "$sha256" \
        --arg sizeStr "$size_in_bytes" --arg signatureStatus "$signature_status" \
        'def opt($s): if $s == "" then null else $s end;
         [{productId:$productId, bundleId:opt($bundleId), displayName:opt($displayName), summary:opt($summary),
           websiteURL:opt($websiteURL), iconURL:opt($iconURL), releaseChannel:opt($releaseChannel),
           minimumMacOS:opt($minimumMacOS), architecture:$architecture, version:opt($version), build:opt($build),
           publishedAt:$publishedAt, releaseNotes:opt($releaseNotes), artifactKind:"dmg",
           artifactUrl:opt($artifactUrl), sha256:opt($sha256),
           sizeInBytes:(if $sizeStr == "" then null else ($sizeStr|tonumber) end), signatureStatus:$signatureStatus}]' \
        > "$updates_json"
fi

tool_key_args=(--key-id "$key_id")
[[ -n "$signing_key_file" ]] && tool_key_args+=(--signing-key-file "$signing_key_file")
tool_gen_args=()
[[ -n "$generated_at" ]] && tool_gen_args=(--generated-at "$generated_at")

auth_header_file="$tmp_dir/auth.header"
if [[ "$need_r2_auth" == true ]]; then
    printf 'Authorization: Bearer %s\n' "$api_token" > "$auth_header_file"
    chmod 600 "$auth_header_file"
fi

api_proto_args=(); [[ "$api_base_url" == https://* ]] && api_proto_args=(--proto '=https')
fb_proto_args=(); [[ "$fallback_index_url" == https://* ]] && fb_proto_args=(--proto '=https')
r2_url="${api_base_url}/accounts/${account_id}/r2/buckets/${bucket}/objects/$(encode_object_key "$r2_key")"

extract_etag() {
    local raw
    raw=$(awk 'tolower($0) ~ /^etag:/ {v=$0; sub(/^[^:]*:[[:space:]]*/, "", v); sub(/\r$/, "", v)} END {if (v != "") print v}' "$1")
    [[ -n "$raw" ]] || return 0
    raw=$(printf '%s' "$raw" | sed -e 's/^[ 	]*//' -e 's/[ 	]*$//')
    if LC_ALL=C grep -q '[[:cntrl:]]' <<< "$raw"; then return 1; fi
    case "$raw" in W/*|w/*) raw="${raw#??}" ;; esac
    if [[ "$raw" == \"*\" ]]; then raw="${raw#\"}"; raw="${raw%\"}"; fi
    [[ -n "$raw" && "$raw" != *\"* && ! "$raw" =~ [[:space:]] ]] || return 1
    printf '"%s"' "$raw"
}

fetch_baseline() {
    local body=$1 mode_out=$2 etag_out=$3 headers code etag
    if [[ -n "$input_index" ]]; then
        cp "$input_index" "$body"; printf 'offline' > "$mode_out"; : > "$etag_out"; return 0
    fi
    if [[ "$need_r2_auth" == true ]]; then
        headers="$tmp_dir/get.headers"
        code=$(curl -sS ${api_proto_args[@]+"${api_proto_args[@]}"} --max-time 60 -H @"$auth_header_file" -D "$headers" -o "$body" -w '%{http_code}' "$r2_url")
        if [[ "$code" == "200" ]]; then
            etag=$(extract_etag "$headers" || true)
            [[ -n "$etag" || "$dry_run" == true ]] || die "R2 GET ${r2_key} 缺少有效 ETag，无法安全执行 If-Match。"
            printf 'existing' > "$mode_out"; printf '%s' "$etag" > "$etag_out"; return 0
        elif [[ "$code" != "404" ]]; then
            echo "读取 R2 产品索引失败：key=${r2_key} HTTP=${code}" >&2; [[ -s "$body" ]] && cat "$body" >&2; exit 1
        fi
        echo "R2 中尚不存在 ${r2_key}（HTTP 404），改用 fallback 基线初始化：${fallback_index_url}"
    fi
    code=$(curl -sSL ${fb_proto_args[@]+"${fb_proto_args[@]}"} --max-time 60 -H "Accept: application/json" -o "$body" -w '%{http_code}' "$fallback_index_url")
    [[ "$code" == "200" ]] || die "拉取 fallback 产品索引失败（HTTP ${code}）：${fallback_index_url}"
    printf 'create' > "$mode_out"; : > "$etag_out"
}

baseline_file="$tmp_dir/baseline.json"; mode_file="$tmp_dir/mode"; etag_file="$tmp_dir/etag"
candidate_file="$tmp_dir/candidate.json"; put_body="$tmp_dir/put.body"; readback_file="$tmp_dir/readback.json"

attempt=1
while (( attempt <= max_retries )); do
    fetch_baseline "$baseline_file" "$mode_file" "$etag_file"
    mode=$(<"$mode_file"); etag=$(<"$etag_file")
    summary_json=$("$tool_bin" update --input "$baseline_file" --updates-json "$updates_json" --output "$candidate_file" \
        "${tool_key_args[@]}" ${tool_gen_args[@]+"${tool_gen_args[@]}"})
    new_seq=$(jq -r '.sequence' <<< "$summary_json")
    products_count=$(jq -r '.productsCount' <<< "$summary_json")
    releases_count=$(jq -r '.releasesCount' <<< "$summary_json")

    if [[ "$dry_run" == true ]]; then
        [[ -n "$output_path" ]] && mkdir -p "$(dirname "$output_path")" && cp "$candidate_file" "$output_path"
        printf '[dry-run] mode=%s key=%s keyId=%s sequence=%s products=%s releases=%s\n' "$mode" "$r2_key" "$key_id" "$new_seq" "$products_count" "$releases_count"
        exit 0
    fi

    cond_header=(-H "If-Match: $etag"); [[ "$mode" == "create" ]] && cond_header=(-H "If-None-Match: *")
    http_code=$(curl -sS ${api_proto_args[@]+"${api_proto_args[@]}"} --max-time 120 --upload-file "$candidate_file" \
        -H @"$auth_header_file" -H "Expect:" -H "Content-Type: application/json; charset=utf-8" \
        -H "Cache-Control: ${INDEX_CACHE_CONTROL}" "${cond_header[@]}" -o "$put_body" -w '%{http_code}' "$r2_url")

    if [[ "$http_code" == "412" ]]; then
        (( attempt == max_retries )) && die "R2 条件更新连续 ${max_retries} 次遭遇 HTTP 412 并发冲突，已中止。"
        echo "检测到 R2 并发写入冲突（HTTP 412，第 ${attempt}/${max_retries} 次），重新拉取并合并重试..." >&2
        sleep "$retry_delay"; attempt=$((attempt + 1)); continue
    fi
    if [[ ! "$http_code" =~ ^2[0-9]{2}$ ]]; then
        echo "上传产品索引至 R2 失败：key=${r2_key} HTTP=${http_code}" >&2; [[ -s "$put_body" ]] && cat "$put_body" >&2; exit 1
    fi
    if [[ -s "$put_body" ]] && grep -q '^[[:space:]]*{' "$put_body"; then
        api_ok=$(jq -r 'if has("success") then (.success|tostring) else "" end' "$put_body" 2>/dev/null || true)
        [[ -z "$api_ok" || "$api_ok" == "true" ]] || { cat "$put_body" >&2; die "R2 上传产品索引返回 success=false。"; }
    fi

    verify_code=$(curl -sS ${api_proto_args[@]+"${api_proto_args[@]}"} --max-time 60 -H @"$auth_header_file" -o "$readback_file" -w '%{http_code}' "$r2_url")
    [[ "$verify_code" == "200" ]] || die "上传后回读 R2 索引失败：key=${r2_key} HTTP=${verify_code}"
    verify_rc=0
    "$tool_bin" verify --input "$readback_file" --min-sequence "$new_seq" --assert-updates-json "$updates_json" "${tool_key_args[@]}" >/dev/null || verify_rc=$?
    if [[ "$verify_rc" == "42" ]]; then
        (( attempt == max_retries )) && die "回读连续 ${max_retries} 次发现本次更新被并发覆盖，已中止。"
        echo "回读校验发现本次更新被并发覆盖（第 ${attempt}/${max_retries} 次），重新拉取并合并重试..." >&2
        sleep "$retry_delay"; attempt=$((attempt + 1)); continue
    elif [[ "$verify_rc" != "0" ]]; then
        exit "$verify_rc"
    fi

    [[ -n "$output_path" ]] && mkdir -p "$(dirname "$output_path")" && cp "$candidate_file" "$output_path"
    echo "已更新并验签 R2 产品索引：${r2_key} (keyId=${key_id}, sequence=${new_seq}, products=${products_count}, releases=${releases_count})"
    exit 0
done
