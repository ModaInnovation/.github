#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
moda_load_config

output=${MODA_PREBUILT:?请指定编译产物路径}
workflow_file="${MODA_WORKFLOW_FILE:-macos.yml}"
test_command="${MODA_TEST_COMMAND:-bash Tests/run.sh}"
mkdir -p "$(dirname "$output")"

# 只复用本仓库 main 推送后通过整套检查的同一提交。PR 和手动运行不能提供发布产物。
restore() {
    local api="repos/$GITHUB_REPOSITORY/actions" run artifact id digest sha archive
    run=$(gh api "$api/workflows/${workflow_file}/runs?event=push&branch=main&status=success&head_sha=$GITHUB_SHA&per_page=1" \
        --jq '.workflow_runs[0] | select(.head_repository.id == .repository.id and .head_branch == "main" and .event == "push" and .conclusion == "success") | .id') || return 1
    [[ "$run" =~ ^[0-9]+$ ]] || return 1
    artifact=$(gh api "$api/runs/$run/artifacts?name=${MODA_ARTIFACT_NAME}" \
        --jq '.artifacts[] | select(.expired == false) | [.id, .digest, .workflow_run.head_sha] | @tsv') || return 1
    read -r id digest sha <<< "$artifact"
    [[ "$id" =~ ^[0-9]+$ && "$sha" == "$GITHUB_SHA" && "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
    archive="$RUNNER_TEMP/${MODA_APP_SLUG}-$id.zip"
    gh api "$api/artifacts/$id/zip" > "$archive" || return 1
    [[ "sha256:$(shasum -a 256 "$archive" | cut -d' ' -f1)" == "$digest" ]] || return 1
    rm -rf "$(dirname "$output")"
    mkdir -p "$(dirname "$output")"
    unzip -o -q "$archive" -d "$(dirname "$output")" || return 1
    [[ -f "$output" ]] || return 1
    chmod 755 "$output"
    [[ $(lipo -archs "$output") == arm64 ]] || return 1
    local appintents_dir
    appintents_dir="$(dirname "$output")/Metadata.appintents"
    if [[ -e "$appintents_dir" ]]; then
        if [[ -L "$appintents_dir" || ! -d "$appintents_dir" ]]; then
            return 1
        fi
        local appintents_links
        appintents_links=$(find "$appintents_dir" -type l) || return 1
        if [[ -n "$appintents_links" ]]; then
            return 1
        fi
    fi
    echo "已校验并复用 main 运行 $run 的编译产物。"
}

if [[ "${1:-}" == --reuse ]] && restore; then
    exit 0
fi

unset GH_TOKEN
echo "运行测试并编译 Apple 芯片版本。"
output_dir=$(dirname "$output")
sparkle=""
release_cache_dir=""
cleanup() {
    if [[ -n "$sparkle" ]]; then
        rm -rf -- "$sparkle"
    fi
    if [[ -n "$release_cache_dir" ]]; then
        rm -rf -- "$release_cache_dir"
    fi
}
trap cleanup EXIT
rm -rf "$output_dir"/*.bundle "$output_dir/Metadata.appintents"
if [[ "${MODA_BUILD_MODE:-swiftc}" == "swiftpm" ]]; then
    if [[ -z "${MODA_COMPILE_SCRIPT:-}" && -f Package.swift ]]; then
        # 仅预置 SwiftPM 原生二进制缓存（不导出 MODA_SPARKLE_ARCHIVE，避免远程包相对路径限制）。
        spm_global_cache="${MODA_SWIFTPM_GLOBAL_CACHE:-$HOME/Library/Caches/org.swift.swiftpm}"
        sparkle_ver=$(bash "$SCRIPT_DIR/sparkle.sh" --version)
        spm_sparkle_artifact="$spm_global_cache/artifacts/https___github_com_sparkle_project_Sparkle_releases_download_${sparkle_ver//./_}_Sparkle_for_Swift_Package_Manager_zip"
        if [[ ! -f "$spm_sparkle_artifact" ]]; then
            sparkle_spm=$(bash "$SCRIPT_DIR/sparkle.sh" --spm)
            mkdir -p "$spm_global_cache/artifacts"
            cp "$sparkle_spm" "${spm_sparkle_artifact}.tmp.$$"
            mv -f "${spm_sparkle_artifact}.tmp.$$" "$spm_sparkle_artifact"
        fi
        swift_cache_args=()
        if [[ -n "${MODA_SWIFTPM_GLOBAL_CACHE:-}" ]]; then
            swift_cache_args=(--cache-path "$spm_global_cache")
        fi
        # 先串行预热调试测试图与共享 SwiftPM 缓存，再通过 APFS 零拷贝克隆与独立 --cache-path 重叠测试执行和 Release 编译。
        swift build --build-tests ${swift_cache_args[@]+"${swift_cache_args[@]}"}
        mkdir -p "${RUNNER_TEMP:-/tmp}"
        release_cache_dir=$(mktemp -d "${RUNNER_TEMP:-/tmp}/spm-cache-release.XXXXXX")
        if [[ -d "$spm_global_cache" ]]; then
            if ! cp -c -R "$spm_global_cache" "$release_cache_dir/cache" 2>/dev/null; then
                rm -rf -- "$release_cache_dir/cache"
                cp -R "$spm_global_cache" "$release_cache_dir/cache"
            fi
        else
            mkdir -p "$release_cache_dir/cache"
        fi
        bash -c "$test_command" &
        test_pid=$!
        compile_status=0
        MODA_SWIFTPM_CACHE_PATH="$release_cache_dir/cache" bash "$SCRIPT_DIR/compile.sh" "" "$output" "$output_dir" || compile_status=$?
        test_status=0
        wait "$test_pid" || test_status=$?
        if (( compile_status != 0 )); then
            exit "$compile_status"
        fi
        exit "$test_status"
    else
        # 自定义编译脚本或非 SwiftPM 根目录沿用串行路径，避免共享全局缓存并发冲突。
        sparkle=$(bash "$SCRIPT_DIR/sparkle.sh")
        bash -c "$test_command"
        bash "$SCRIPT_DIR/compile.sh" "$sparkle" "$output" "$output_dir"
    fi
else
    sparkle=$(bash "$SCRIPT_DIR/sparkle.sh")
    bash -c "$test_command" &
    test_pid=$!
    compile_status=0
    bash "$SCRIPT_DIR/compile.sh" "$sparkle" "$output" "$output_dir" || compile_status=$?
    test_status=0
    wait "$test_pid" || test_status=$?
    if (( compile_status != 0 )); then
        exit "$compile_status"
    fi
    exit "$test_status"
fi
